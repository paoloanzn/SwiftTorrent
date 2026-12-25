#include "TorrentBridge.h"
#include <libtorrent/load_torrent.hpp>
#include <libtorrent/magnet_uri.hpp>
#include <libtorrent/read_resume_data.hpp>
#include <libtorrent/session.hpp>
#include <libtorrent/torrent_status.hpp>
#include <libtorrent/write_resume_data.hpp>
#include <libtorrent/alert_types.hpp>
#include <algorithm>
#include <chrono>
#include <libproc.h>
#include <netinet/tcp.h>
#include <stdexcept>
#include <sys/resource.h>
#include <unistd.h>

namespace lt = libtorrent;
using S = lt::settings_pack;
using Clock = std::chrono::steady_clock;
using namespace std::chrono_literals;

// Only change this process's soft limit. Never assume the raise succeeded.
int32_t st_raise_file_limit(void) {
    rlimit limit{};
    if (getrlimit(RLIMIT_NOFILE, &limit) != 0) return 256;
    auto current = limit.rlim_cur;
    limit.rlim_cur = std::min<rlim_t>(4096, limit.rlim_max);
    if (current < limit.rlim_cur && setrlimit(RLIMIT_NOFILE, &limit) == 0)
        current = limit.rlim_cur;
    return int32_t(std::min<rlim_t>(current, INT32_MAX));
}

static bool exhausted(lt::error_code const &error) {
    using namespace boost::system::errc;
    return error == too_many_files_open || error == too_many_files_open_in_system;
}

static void resume(lt::torrent_handle const &handle) {
    handle.clear_error();
    // A write failure can switch a non-auto-managed torrent to upload-only
    // without pausing it. resume() alone does not leave that state.
    handle.unset_flags(lt::torrent_flags::upload_mode);
    handle.resume();
}

struct Activity {
    bool manuallyPaused = false;
    int trackerPeers = -1, dhtPeers = -1;
    Clock::time_point retry{}, lastAttempt{};
    int delay = 1;
    lt::error_code diskError;
};

// The C boundary never lets a libtorrent exception unwind through Swift.
template<typename F>
static const char *attempt(F body) noexcept {
    try {
        body();
        return nullptr;
    } catch (const std::exception &error) {
        thread_local std::string message;
        message = error.what();
        return message.c_str();
    } catch (...) {
        return "Unknown libtorrent error";
    }
}

// Reserve room for AppKit, trackers, DHT/listeners, incoming connections,
// and atomic checkpoint writes even under a restrictive launch policy.
struct Budget {
    int limit = st_raise_file_limit();
    int reserve = std::min(128, limit / 2);
    int files = std::clamp((limit - reserve) / 5, 1, 64);
    int peers = std::clamp(limit - reserve - files, 2, 200);
};

static S settings(bool loopback, Budget const &budget) {
    S config;
    config.set_str(S::user_agent, "SwiftTorrent/1.1");
    config.set_bool(S::ssrf_mitigation, true);
    config.set_bool(S::validate_https_trackers, true);
    config.set_int(S::alert_mask, static_cast<std::uint32_t>(lt::alert_category::error | lt::alert_category::tracker));
    config.set_int(S::connections_limit, budget.peers);
    config.set_int(S::file_pool_size, budget.files);
    config.set_int(S::connection_speed, std::min(16, budget.peers));
    config.set_int(S::torrent_connect_boost, std::min(16, budget.peers));
    config.set_bool(S::smooth_connects, true);
    config.set_int(S::peer_turnover_interval, 120);
    if (!loopback) {
        config.set_str(S::dht_bootstrap_nodes, "dht.libtorrent.org:25401,router.bittorrent.com:6881,dht.transmissionbt.com:6881");
    } else {
        config.set_str(S::listen_interfaces, "127.0.0.1:0");
        config.set_str(S::outgoing_interfaces, "127.0.0.1");
        config.set_bool(S::enable_dht, false);
        config.set_bool(S::enable_lsd, false);
        config.set_bool(S::enable_upnp, false);
        config.set_bool(S::enable_natpmp, false);
    }
    return config;
}

struct STSession {
    Budget budget;
    int connections = budget.peers, files = budget.files, attempts = 16;
    Clock::time_point lastCut{}, nextGrowth{};
    lt::session network;
    std::vector<lt::torrent_status> rows;
    std::vector<Activity> activity;
    std::vector<char> checkpoint;
    std::string error;

    explicit STSession(bool loopback) : network(lt::session_params(settings(loopback, budget))) {}

    void applyBudget() {
        S change;
        change.set_int(S::connections_limit, connections);
        change.set_int(S::file_pool_size, files);
        change.set_int(S::connection_speed, std::min(attempts, connections));
        change.set_int(S::torrent_connect_boost, std::min(16, connections));
        network.apply_settings(change);
    }

    void backOff() {
        auto now = Clock::now();
        nextGrowth = now + 60s;
        if (lastCut != Clock::time_point{} && now - lastCut < 5s) return;
        lastCut = now;
        connections = std::max(2, connections / 2);
        files = std::max(1, files / 2);
        applyBudget();
        for (auto const &row : rows) row.handle.flush_cache();
    }

    void drainAlerts() {
        std::vector<lt::alert *> alerts;
        network.pop_alerts(&alerts);
        for (auto *item : alerts) {
            auto *file = lt::alert_cast<lt::file_error_alert>(item);
            auto *tracker = lt::alert_cast<lt::tracker_reply_alert>(item);
            auto *failed = lt::alert_cast<lt::tracker_error_alert>(item);
            auto *dht = lt::alert_cast<lt::dht_reply_alert>(item);
            if (!file && !tracker && !failed && !dht) continue;
            auto const &handle = static_cast<lt::torrent_alert *>(item)->handle;
            auto it = std::find_if(rows.begin(), rows.end(), [&](auto const &r) { return r.handle == handle; });
            if (it == rows.end()) continue;
            auto &state = activity[it - rows.begin()];
            if (file && !state.manuallyPaused) state.diskError = file->error;
            if (tracker) state.trackerPeers = tracker->num_peers;
            if (failed) state.trackerPeers = -2;
            if (dht) state.dhtPeers = dht->num_peers;
        }
    }

    void recover(size_t i) {
        auto &state = activity[i];
        auto const &row = rows[i];
        if (state.manuallyPaused) return;
        auto now = Clock::now();
        auto error = row.errc ? row.errc : state.diskError;
        if (error && !exhausted(error)) {
            state.retry = {}; // Permission, data, and disk-full errors need attention.
            return;
        }
        if (state.retry == Clock::time_point{}) {
            if (!exhausted(error)) return;
            backOff();
            if (now - state.lastAttempt > 60s) state.delay = 1;
            state.retry = now + std::chrono::seconds(state.delay);
        } else if (!error && !(row.flags & (lt::torrent_flags::paused | lt::torrent_flags::upload_mode))) {
            state.retry = {}; // Confirm that the asynchronous resume took effect.
        } else if (now >= state.retry) {
            backOff();
            resume(row.handle);
            state.lastAttempt = now;
            state.delay = std::min(30, state.delay * 2);
            state.diskError.clear();
            state.retry = now + std::chrono::seconds(state.delay);
        }
    }

    void add(lt::add_torrent_params params) {
        params.flags &= ~lt::torrent_flags::auto_managed;
        params.flags |= lt::torrent_flags::duplicate_is_error;
        bool paused = bool(params.flags & lt::torrent_flags::paused);
        if (!paused) params.flags &= ~lt::torrent_flags::upload_mode;
        auto handle = network.add_torrent(std::move(params));
        rows.emplace_back().handle = handle;
        activity.emplace_back().manuallyPaused = paused;
    }
};

const char *st_open(bool loopback, STSession **result) {
    return attempt([&] { *result = new STSession(loopback); });
}

void st_close(STSession *s) { delete s; }

const char *st_add(STSession *s, const char *source, const char *path) {
    return attempt([&] {
        auto params = source[0] == '/' ? lt::load_torrent_file(source) : lt::parse_magnet_uri(source);
        params.save_path = path;
        params.flags &= ~lt::torrent_flags::paused;
        s->add(std::move(params));
    });
}

const char *st_restore(STSession *s, const void *bytes, size_t count) {
    return attempt([&] {
        lt::span<char const> data{static_cast<const char *>(bytes), static_cast<ptrdiff_t>(count)};
        s->add(lt::read_resume_data(data));
    });
}

const char *st_checkpoint(STSession *s, size_t index, bool flush, const void **bytes, size_t *count) {
    return attempt([&] {
        auto flags = lt::torrent_handle::save_info_dict;
        if (flush) flags |= lt::torrent_handle::flush_disk_cache;
        auto params = s->rows.at(index).handle.get_resume_data(flags);
        // Persist intent, not libtorrent's temporary pause after a disk error.
        if (!s->activity.at(index).manuallyPaused)
            params.flags &= ~(lt::torrent_flags::paused | lt::torrent_flags::upload_mode);
        s->checkpoint = lt::write_resume_data_buf(params);
        *bytes = s->checkpoint.data();
        *count = s->checkpoint.size();
    });
}

const char *st_pause(STSession *s, size_t index, bool paused) {
    return attempt([&] {
        auto &handle = s->rows.at(index).handle;
        if (paused) handle.pause();
        else resume(handle);
        auto &state = s->activity.at(index);
        state.manuallyPaused = paused;
        state.retry = {};
        state.diskError.clear();
    });
}

const char *st_remove(STSession *s, size_t index) {
    return attempt([&] {
        s->network.remove_torrent(s->rows.at(index).handle); // Never delete files.
        s->rows.erase(s->rows.begin() + index);
        s->activity.erase(s->activity.begin() + index);
    });
}

const char *st_refresh(STSession *s) {
    return attempt([&] {
        // One network-thread round trip for all rows, without per-piece bitmaps.
        s->network.refresh_torrent_status(&s->rows,
            lt::torrent_handle::query_name | lt::torrent_handle::query_save_path);
        s->drainAlerts();
        for (size_t i = 0; i < s->rows.size(); ++i) s->recover(i);
    });
}

const char *st_reannounce(STSession *s, size_t index) {
    return attempt([&] {
        auto const &row = s->rows.at(index);
        if (!(row.flags & lt::torrent_flags::paused)) row.handle.force_reannounce();
    });
}

const char *st_back_off(STSession *s) {
    return attempt([&] { s->backOff(); });
}

const char *st_tune(STSession *s, int32_t upload, int32_t attempts, int32_t queueSeconds) {
    return attempt([&] {
        S change;
        change.set_int(S::upload_rate_limit, upload);
        change.set_int(S::connection_speed, std::min(int(attempts), s->connections));
        change.set_int(S::request_queue_time, queueSeconds);
        s->network.apply_settings(change);
        s->attempts = attempts;
    });
}

const char *st_network(STSession *s, STNetwork *out) {
    return attempt([&] {
        // libtorrent's peer_info.rtt measures the initial handshake. Sample
        // current smoothed TCP RTTs locally, without sending probe traffic.
        std::vector<proc_fdinfo> fds(std::min(8192, s->budget.limit));
        int bytes = proc_pidinfo(getpid(), PROC_PIDLISTFDS, 0, fds.data(), int(fds.size() * sizeof(proc_fdinfo)));
        int count = std::max(0, bytes) / int(sizeof(proc_fdinfo));
        std::vector<int> times;
        for (int i = 0; i < count; ++i) {
            if (fds[i].proc_fdtype != PROX_FDTYPE_SOCKET) continue;
            tcp_connection_info info{};
            socklen_t size = sizeof(info);
            if (getsockopt(fds[i].proc_fd, IPPROTO_TCP, TCP_CONNECTION_INFO, &info, &size) == 0
                && info.tcpi_state == TSI_S_ESTABLISHED && info.tcpi_srtt > 0)
                times.push_back(int(info.tcpi_srtt));
        }
        std::sort(times.begin(), times.end());
        int free = s->budget.limit - count;
        if (count && free < s->budget.reserve / 2) s->backOff();
        else if (count && free >= s->budget.reserve && Clock::now() >= s->nextGrowth
                 && (s->connections < s->budget.peers || s->files < s->budget.files)) {
            s->connections = std::min(s->budget.peers, s->connections + 8);
            s->files = std::min(s->budget.files, s->files + 4);
            s->applyBudget();
            s->nextGrowth = Clock::now() + 30s;
        }
        *out = {count, s->budget.limit, s->connections, s->files,
                times.size() < 3 ? 0 : times[times.size()/2], s->connections < s->budget.peers};
    });
}

const char *st_status(STSession *s, size_t index, STStatus *out) {
    return attempt([&] {
        using Status = lt::torrent_status;
        auto const &row = s->rows.at(index);
        STPhase phase = STDownloading;
        switch (row.state) {
            case Status::checking_files:
            case Status::checking_resume_data: phase = STChecking; break;
            case Status::downloading_metadata: phase = STMetadata; break;
            case Status::finished:
            case Status::seeding: phase = STSeeding; break;
            default: break;
        }
        auto const &state = s->activity.at(index);
        auto error = row.errc ? row.errc : state.diskError;
        int seconds = 0;
        if (!state.manuallyPaused && state.retry != Clock::time_point{}) {
            auto left = std::chrono::ceil<std::chrono::seconds>(state.retry - Clock::now());
            seconds = std::max(1, int(left.count()));
        }
        s->error = error && !seconds && !state.manuallyPaused ? error.message() : "";
        *out = {row.name.c_str(), row.save_path.c_str(), s->error.c_str(),
                row.total_wanted_done, row.total_wanted, row.download_payload_rate,
                row.upload_payload_rate, row.num_peers, row.list_peers,
                std::max(0, row.num_connections - row.num_peers), row.connect_candidates,
                state.trackerPeers, state.dhtPeers, seconds, row.progress, phase,
                state.manuallyPaused || (!seconds && bool(row.flags & lt::torrent_flags::paused)),
                bool(row.need_save_resume_data)};
    });
}

const char *st_port(STSession *s, uint16_t *port) {
    return attempt([&] { *port = s->network.listen_port(); });
}
