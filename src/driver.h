#pragma once

#ifndef NOMINMAX
#define NOMINMAX
#endif
#ifndef IDDCX_VERSION_MAJOR
#define IDDCX_VERSION_MAJOR 1
#endif
#ifndef IDDCX_VERSION_MINOR
#define IDDCX_VERSION_MINOR 4
#endif
#ifndef IDDCX_MINIMUM_VERSION_REQUIRED
#define IDDCX_MINIMUM_VERSION_REQUIRED 4
#endif
#include <windows.h>
#include <bugcodes.h>
#include <wudfwdm.h>
#include <wdf.h>
#include <wingdi.h>
#include <d3d11_2.h>
#include <dxgi1_5.h>
#include <iddcx.h>

#include <array>
#include <cstdint>
#include <memory>
#include <mutex>

#include "../include/yaoying_idd_ioctl.h"
#include "swapchain.h"

namespace yaoying::idd {

struct MonitorModeSpec {
    uint32_t width = 1920;
    uint32_t height = 1080;
    uint32_t refreshHz = 60;
    uint32_t scalePercent = 100;
};

/** 单个虚拟监视器实例上下文（挂载于 IDDCX_MONITOR 对象）。 */
class MonitorContext {
public:
    MonitorContext(IDDCX_MONITOR monitor, uint32_t connectorIndex, const MonitorModeSpec &spec);
    ~MonitorContext();

    IDDCX_MONITOR handle() const { return monitor_; }
    uint32_t connectorIndex() const { return connectorIndex_; }
    MonitorModeSpec modeSpec() const { return spec_; }

    void assignSwapChain(IDDCX_SWAPCHAIN swapChain, LUID renderAdapter, HANDLE newFrameEvent);
    void unassignSwapChain();

private:
    IDDCX_MONITOR monitor_ = nullptr;
    uint32_t connectorIndex_ = 0;
    MonitorModeSpec spec_{};
    std::mutex swapChainMutex_;
    std::unique_ptr<SwapChainProcessor> processor_;
};

/** 间接显示适配器上下文（挂载于 WDFDEVICE 对象），管理最多 4 块动态虚拟扩展屏。 */
class AdapterContext {
public:
    explicit AdapterContext(WDFDEVICE device);
    ~AdapterContext();

    NTSTATUS initAdapterAsync();
    void onAdapterInitFinished(IDDCX_ADAPTER adapter, NTSTATUS status);

    NTSTATUS ensureMonitor(const YaoyingIddEnsureRequest &req, YaoyingIddEnsureResponse &resp);
    NTSTATUS removeMonitor(uint32_t monitorId);
    YaoyingIddStatusResponse queryStatus();
    void removeAllMonitors();

private:
    struct MonitorSlot {
        bool active = false;
        uint32_t monitorId = 0;
        MonitorModeSpec spec{};
        IDDCX_MONITOR monitor = nullptr;
    };

    NTSTATUS createAndArriveMonitorLocked(uint32_t slotIdx,
                                          const MonitorModeSpec &spec,
                                          uint32_t &outMonitorId);
    void departMonitorLocked(MonitorSlot &slot);

    WDFDEVICE device_ = nullptr;
    IDDCX_ADAPTER adapter_ = nullptr;
    bool adapterReady_ = false;
    std::mutex mutex_;
    std::array<MonitorSlot, kYaoyingIddMaxMonitors> slots_{};
};

} // namespace yaoying::idd
