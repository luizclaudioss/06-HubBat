#pragma once
// Push-event emitter for macOS IOKit HID devices: holds matching collections open read-only and
// requests a refresh when a decoder recognises a meaningful state change (e.g. a device waking up
// behind a receiver that stays plugged in). Nothing is ever written to a device.
#include "platform_compat.h"

#include <functional>
#include <memory>
#include <string>
#include <vector>

#include "drivers/event_decoders.h"
#include "event_source.h"

class HidEventListener final : public IEventSource {
public:
    using Log = std::function<void(const std::wstring&)>;
    explicit HidEventListener(std::vector<std::unique_ptr<IHidEventDecoder>> decoders, Log log = {});
    ~HidEventListener() override;
    HidEventListener(const HidEventListener&) = delete;
    HidEventListener& operator=(const HidEventListener&) = delete;

    bool Start(IRefreshSink& sink) override;
    void Stop() override;
    void DevicesChanged() override;

private:
    std::vector<std::unique_ptr<IHidEventDecoder>> decoders_;
    SignalEdges edges_;  // survives Reopen, so a reopened device's first repeat is not news
    Log log_;
    IRefreshSink* sink_ = nullptr;
    struct Impl;
    std::unique_ptr<Impl> impl_;
};
