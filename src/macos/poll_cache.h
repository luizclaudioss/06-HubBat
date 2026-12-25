#pragma once
// Pure C++17 caching, rate-limiting, pruning, and coalescing primitives for the macOS runtime.
// Kept independent of Objective-C/AppKit/IOKit so unit tests can exercise every rule directly.

#include <algorithm>
#include <cstddef>
#include <cstdint>
#include <map>
#include <string>
#include <unordered_map>
#include <unordered_set>
#include <vector>

namespace macos_eff {

// Adaptive TTL cache keyed by an invalidation token (for example, connected BT addresses).
template <typename T>
class TtlCache {
public:
    bool TryGet(const std::string& key, uint64_t nowMs, T& out) const {
        if (!hasValue_ || key != key_) return false;
        if (nowMs < fetchedAtMs_ || nowMs - fetchedAtMs_ >= ttlMs_) return false;
        out = value_;
        return true;
    }

    void Store(const std::string& key, T value, uint64_t nowMs, uint64_t ttlMs) {
        key_ = key;
        value_ = std::move(value);
        fetchedAtMs_ = nowMs;
        ttlMs_ = ttlMs;
        hasValue_ = true;
    }

    void Invalidate() {
        hasValue_ = false;
        key_.clear();
        fetchedAtMs_ = 0;
        ttlMs_ = 0;
    }

    bool Valid(const std::string& key, uint64_t nowMs) const {
        return hasValue_ && key == key_ && nowMs >= fetchedAtMs_ && (nowMs - fetchedAtMs_ < ttlMs_);
    }

private:
    bool hasValue_ = false;
    std::string key_;
    T value_{};
    uint64_t fetchedAtMs_ = 0;
    uint64_t ttlMs_ = 0;
};

// Bounds CoreBluetooth active scanning to finite windows with per-reason cooldowns.
class BleScanGate {
public:
    // Returns true if a scan window should start now. If true, outDurationMs is set to durationMs.
    bool TryRequestScan(const std::string& reason,
                        uint64_t nowMs,
                        uint64_t durationMs,
                        uint64_t cooldownMs,
                        uint64_t& outDurationMs) {
        if (durationMs == 0) return false;
        auto it = lastRequestByReason_.find(reason);
        if (it != lastRequestByReason_.end() && nowMs >= it->second && nowMs - it->second < cooldownMs) {
            return false;
        }
        // If already scanning with enough time left, record cooldown and avoid restarting scan.
        if (nowMs < scanUntilMs_ && scanUntilMs_ - nowMs >= durationMs / 2) {
            lastRequestByReason_[reason] = nowMs;
            return false;
        }
        lastRequestByReason_[reason] = nowMs;
        uint64_t desiredEnd = nowMs + durationMs;
        if (desiredEnd > scanUntilMs_) scanUntilMs_ = desiredEnd;
        outDurationMs = durationMs;
        return true;
    }

    uint64_t ScanUntilMs() const { return scanUntilMs_; }

    void ClearScanActive() { scanUntilMs_ = 0; }

    void Reset() {
        lastRequestByReason_.clear();
        scanUntilMs_ = 0;
    }

private:
    std::unordered_map<std::string, uint64_t> lastRequestByReason_;
    uint64_t scanUntilMs_ = 0;
};

// Removes map entries older than maxAgeMs and caps map size at maxEntries (evicting oldest ticks).
template <typename Key, typename Value, typename TickFn>
void PruneAndCapByTick(std::map<Key, Value>& map,
                       uint64_t nowMs,
                       uint64_t maxAgeMs,
                       size_t maxEntries,
                       TickFn tickOf) {
    for (auto it = map.begin(); it != map.end();) {
        uint64_t tick = tickOf(it->second);
        if (nowMs >= tick && nowMs - tick > maxAgeMs) {
            it = map.erase(it);
        } else {
            ++it;
        }
    }
    if (map.size() <= maxEntries) return;

    std::vector<std::pair<uint64_t, Key>> entries;
    entries.reserve(map.size());
    for (const auto& [k, v] : map) {
        entries.emplace_back(tickOf(v), k);
    }
    std::sort(entries.begin(), entries.end(), [](const auto& a, const auto& b) {
        return a.first < b.first;
    });
    size_t toDrop = map.size() - maxEntries;
    for (size_t i = 0; i < toDrop; ++i) {
        map.erase(entries[i].second);
    }
}

// Tracks HID registry IDs already probed by generic HID battery discovery with no battery element.
class NegativeProbeCache {
public:
    bool Contains(uint64_t registryId) const {
        return registryId != 0 && ids_.count(registryId) != 0;
    }

    void Insert(uint64_t registryId) {
        if (registryId != 0) ids_.insert(registryId);
    }

    void PruneTo(const std::unordered_set<uint64_t>& liveIds) {
        for (auto it = ids_.begin(); it != ids_.end();) {
            if (liveIds.count(*it) == 0) it = ids_.erase(it);
            else ++it;
        }
    }

    void Clear() { ids_.clear(); }
    size_t Size() const { return ids_.size(); }

private:
    std::unordered_set<uint64_t> ids_;
};

// Suppresses redundant writes or redraws when a serialized signature is unchanged.
class ChangeMemo {
public:
    bool Update(const std::string& signature) {
        if (valid_ && last_ == signature) return false;
        last_ = signature;
        valid_ = true;
        return true;
    }

    void Reset() {
        valid_ = false;
        last_.clear();
    }

    bool Valid() const { return valid_; }

private:
    bool valid_ = false;
    std::string last_;
};

// Coalesces multiple delayed refresh requests, always keeping the earliest pending deadline.
class CoalescedDeadline {
public:
    // Returns true if the caller should arm/re-arm the underlying timer for the returned delay.
    bool Schedule(uint64_t nowMs, uint64_t delayMs, uint64_t& outEffectiveDelayMs) {
        uint64_t target = nowMs + delayMs;
        if (pending_ && deadlineMs_ <= target) {
            outEffectiveDelayMs = (deadlineMs_ > nowMs) ? (deadlineMs_ - nowMs) : 0;
            return false;
        }
        pending_ = true;
        deadlineMs_ = target;
        outEffectiveDelayMs = delayMs;
        return true;
    }

    bool Fire() {
        if (!pending_) return false;
        pending_ = false;
        deadlineMs_ = 0;
        return true;
    }

    bool Pending() const { return pending_; }
    uint64_t DeadlineMs() const { return deadlineMs_; }

    void Reset() {
        pending_ = false;
        deadlineMs_ = 0;
    }

private:
    bool pending_ = false;
    uint64_t deadlineMs_ = 0;
};

}  // namespace macos_eff
