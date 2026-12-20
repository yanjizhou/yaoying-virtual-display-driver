#include "driver.h"
#include "edid.h"

#include <algorithm>
#include <cstring>
#include <vector>

using namespace yaoying::idd;

namespace {

struct AdapterContextWrapper {
    AdapterContext *context = nullptr;
    void cleanup()
    {
        delete context;
        context = nullptr;
    }
};

struct AdapterObjectContext {
    AdapterContext *context = nullptr;
};

struct MonitorContextWrapper {
    MonitorContext *context = nullptr;
    void cleanup()
    {
        delete context;
        context = nullptr;
    }
};

WDF_DECLARE_CONTEXT_TYPE_WITH_NAME(AdapterContextWrapper, getAdapterContextWrapper);
WDF_DECLARE_CONTEXT_TYPE_WITH_NAME(AdapterObjectContext, getAdapterObjectContext);
WDF_DECLARE_CONTEXT_TYPE_WITH_NAME(MonitorContextWrapper, getMonitorContextWrapper);

class AdapterInstanceRegistry {
public:
    void registerInstance(AdapterContext *ctx)
    {
        std::lock_guard<std::mutex> lock(mu_);
        if (std::find(instances_.begin(), instances_.end(), ctx) == instances_.end()) {
            instances_.push_back(ctx);
        }
    }
    void unregisterInstance(AdapterContext *ctx)
    {
        std::lock_guard<std::mutex> lock(mu_);
        instances_.erase(std::remove(instances_.begin(), instances_.end(), ctx), instances_.end());
    }
    AdapterContext *latestInstance()
    {
        std::lock_guard<std::mutex> lock(mu_);
        return instances_.empty() ? nullptr : instances_.back();
    }

private:
    std::mutex mu_;
    std::vector<AdapterContext *> instances_;
};

AdapterInstanceRegistry &adapterRegistry()
{
    static AdapterInstanceRegistry reg;
    return reg;
}

void fillSignalInfo(DISPLAYCONFIG_VIDEO_SIGNAL_INFO &mode,
                    uint32_t width,
                    uint32_t height,
                    uint32_t refreshHz,
                    bool monitorMode)
{
    std::memset(&mode, 0, sizeof(mode));
    const uint32_t hTotal = width + 160u;
    const uint32_t vTotal = height + 45u;
    mode.totalSize.cx = hTotal;
    mode.totalSize.cy = vTotal;
    mode.activeSize.cx = width;
    mode.activeSize.cy = height;
    // IddCx eddivalidation requires vSyncFreqDivider == 0 for monitor modes and >= 1 (1) for target modes.
    mode.AdditionalSignalInfo.vSyncFreqDivider = monitorMode ? 0u : 1u;
    mode.AdditionalSignalInfo.videoStandard = 255;
    mode.vSyncFreq.Numerator = refreshHz;
    mode.vSyncFreq.Denominator = 1;
    mode.hSyncFreq.Numerator = refreshHz * vTotal;
    mode.hSyncFreq.Denominator = 1;
    mode.pixelRate = static_cast<UINT64>(hTotal) * vTotal * refreshHz;
    mode.scanLineOrdering = DISPLAYCONFIG_SCANLINE_ORDERING_PROGRESSIVE;
}

IDDCX_MONITOR_MODE createMonitorMode(uint32_t width,
                                     uint32_t height,
                                     uint32_t refreshHz,
                                     IDDCX_MONITOR_MODE_ORIGIN origin)
{
    IDDCX_MONITOR_MODE mode{};
    mode.Size = sizeof(mode);
    mode.Origin = origin;
    fillSignalInfo(mode.MonitorVideoSignalInfo, width, height, refreshHz, true);
    return mode;
}

IDDCX_TARGET_MODE createTargetMode(uint32_t width, uint32_t height, uint32_t refreshHz)
{
    IDDCX_TARGET_MODE mode{};
    mode.Size = sizeof(mode);
    fillSignalInfo(mode.TargetVideoSignalInfo.targetVideoSignalInfo, width, height, refreshHz, false);
    return mode;
}

std::vector<MonitorModeSpec> buildCandidateModes(const MonitorModeSpec &preferred)
{
    std::vector<MonitorModeSpec> modes;
    modes.push_back(preferred);

    static constexpr MonitorModeSpec kDefaults[] = {
        {1920, 1080, 60, 100},
        {2560, 1440, 60, 150},
        {2560, 1600, 60, 150},
        {1920, 1200, 60, 125},
        {2880, 1920, 60, 200},
        {3840, 2160, 60, 200},
        {1920, 1080, 120, 100},
        {1280, 720, 60, 100},
        {1080, 1920, 60, 100},
    };

    for (const auto &cand : kDefaults) {
        const bool duplicate = std::any_of(modes.begin(), modes.end(), [&](const MonitorModeSpec &m) {
            return m.width == cand.width && m.height == cand.height && m.refreshHz == cand.refreshHz;
        });
        if (!duplicate) {
            modes.push_back(cand);
        }
    }
    return modes;
}

} // namespace

namespace yaoying::idd {

MonitorContext::MonitorContext(IDDCX_MONITOR monitor,
                               uint32_t connectorIndex,
                               const MonitorModeSpec &spec)
    : monitor_(monitor),
      connectorIndex_(connectorIndex),
      spec_(spec)
{
}

MonitorContext::~MonitorContext()
{
    unassignSwapChain();
}

void MonitorContext::assignSwapChain(IDDCX_SWAPCHAIN swapChain,
                                     LUID renderAdapter,
                                     HANDLE newFrameEvent)
{
    std::lock_guard<std::mutex> lock(swapChainMutex_);
    processor_.reset();

    auto d3dDevice = std::make_shared<Direct3DDevice>(renderAdapter);
    if (FAILED(d3dDevice->init())) {
        WdfObjectDelete(swapChain);
        return;
    }

    processor_ = std::make_unique<SwapChainProcessor>(swapChain, std::move(d3dDevice), newFrameEvent);
}

void MonitorContext::unassignSwapChain()
{
    std::lock_guard<std::mutex> lock(swapChainMutex_);
    processor_.reset();
}

AdapterContext::AdapterContext(WDFDEVICE device)
    : device_(device)
{
    adapterRegistry().registerInstance(this);
}

AdapterContext::~AdapterContext()
{
    adapterRegistry().unregisterInstance(this);
    removeAllMonitors();
}

NTSTATUS AdapterContext::initAdapterAsync()
{
    IDDCX_ADAPTER_CAPS caps{};
    caps.Size = sizeof(caps);
    caps.MaxMonitorsSupported = kYaoyingIddMaxMonitors;
    caps.EndPointDiagnostics.Size = sizeof(caps.EndPointDiagnostics);
    caps.EndPointDiagnostics.GammaSupport = IDDCX_FEATURE_IMPLEMENTATION_NONE;
    caps.EndPointDiagnostics.TransmissionType = IDDCX_TRANSMISSION_TYPE_WIRED_OTHER;
    caps.EndPointDiagnostics.pEndPointFriendlyName = L"Yaoying Virtual Display Adapter";
    caps.EndPointDiagnostics.pEndPointManufacturerName = L"Yaoying";
    caps.EndPointDiagnostics.pEndPointModelName = L"Yaoying IddCx 1.4";

    IDDCX_ENDPOINT_VERSION version{};
    version.Size = sizeof(version);
    version.MajorVer = 1;
    version.MinorVer = 0;
    caps.EndPointDiagnostics.pFirmwareVersion = &version;
    caps.EndPointDiagnostics.pHardwareVersion = &version;

    WDF_OBJECT_ATTRIBUTES adapterAttributes;
    WDF_OBJECT_ATTRIBUTES_INIT_CONTEXT_TYPE(&adapterAttributes, AdapterObjectContext);

    IDARG_IN_ADAPTER_INIT adapterInit{};
    adapterInit.WdfDevice = device_;
    adapterInit.pCaps = &caps;
    adapterInit.ObjectAttributes = &adapterAttributes;

    IDARG_OUT_ADAPTER_INIT adapterInitOut{};
    const NTSTATUS status = IddCxAdapterInitAsync(&adapterInit, &adapterInitOut);
    if (NT_SUCCESS(status)) {
        if (auto *objCtx = getAdapterObjectContext(adapterInitOut.AdapterObject)) {
            objCtx->context = this;
        }
        std::lock_guard<std::mutex> lock(mutex_);
        adapter_ = adapterInitOut.AdapterObject;
    }
    return status;
}

void AdapterContext::onAdapterInitFinished(IDDCX_ADAPTER adapter, NTSTATUS status)
{
    std::lock_guard<std::mutex> lock(mutex_);
    adapter_ = adapter;
    adapterReady_ = NT_SUCCESS(status);
}

NTSTATUS AdapterContext::createAndArriveMonitorLocked(uint32_t slotIdx,
                                                      const MonitorModeSpec &spec,
                                                      uint32_t &outMonitorId)
{
    if (!adapterReady_ || adapter_ == nullptr) {
        return STATUS_DEVICE_NOT_READY;
    }

    auto edid = buildVirtualMonitorEdid(spec.width, spec.height, spec.refreshHz, slotIdx + 1u);

    IDDCX_MONITOR_INFO monitorInfo{};
    monitorInfo.Size = sizeof(monitorInfo);
    // Console IddCx adapters reject DISPLAYCONFIG_OUTPUT_TECHNOLOGY_INDIRECT_VIRTUAL with STATUS_INVALID_PARAMETER;
    // match Microsoft's official IddSampleDriver using DISPLAYCONFIG_OUTPUT_TECHNOLOGY_HDMI.
    monitorInfo.MonitorType = DISPLAYCONFIG_OUTPUT_TECHNOLOGY_HDMI;
    monitorInfo.ConnectorIndex = slotIdx;
    monitorInfo.MonitorDescription.Size = sizeof(monitorInfo.MonitorDescription);
    monitorInfo.MonitorDescription.Type = IDDCX_MONITOR_DESCRIPTION_TYPE_EDID;
    monitorInfo.MonitorDescription.DataSize = static_cast<UINT>(edid.size());
    monitorInfo.MonitorDescription.pData = edid.data();

    // 构造稳定唯一的 ContainerId，便于 Windows 记住副屏排列位置与缩放偏好。
    monitorInfo.MonitorContainerId.Data1 = 0x59414F59u; // 'YAOY'
    monitorInfo.MonitorContainerId.Data2 = 0x4944u;     // 'ID'
    monitorInfo.MonitorContainerId.Data3 = static_cast<unsigned short>(0x1000u + slotIdx);
    const unsigned char kContainerTail[8] = {
        'Y', 'A', 'O', 'Y', 'I', 'N', 'G', static_cast<unsigned char>(slotIdx & 0xFFu)
    };
    std::memcpy(monitorInfo.MonitorContainerId.Data4, kContainerTail, sizeof(kContainerTail));

    WDF_OBJECT_ATTRIBUTES attr;
    WDF_OBJECT_ATTRIBUTES_INIT_CONTEXT_TYPE(&attr, MonitorContextWrapper);
    attr.EvtCleanupCallback = [](WDFOBJECT object) {
        auto *wrapper = getMonitorContextWrapper(object);
        if (wrapper) {
            wrapper->cleanup();
        }
    };

    IDARG_IN_MONITORCREATE monitorCreate{};
    monitorCreate.ObjectAttributes = &attr;
    monitorCreate.pMonitorInfo = &monitorInfo;

    IDARG_OUT_MONITORCREATE monitorCreateOut{};
    NTSTATUS status = IddCxMonitorCreate(adapter_, &monitorCreate, &monitorCreateOut);
    if (!NT_SUCCESS(status)) {
        return status;
    }

    auto *wrapper = getMonitorContextWrapper(monitorCreateOut.MonitorObject);
    wrapper->context = new MonitorContext(monitorCreateOut.MonitorObject, slotIdx, spec);

    IDARG_OUT_MONITORARRIVAL arrivalOut{};
    status = IddCxMonitorArrival(monitorCreateOut.MonitorObject, &arrivalOut);
    if (!NT_SUCCESS(status)) {
        WdfObjectDelete(monitorCreateOut.MonitorObject);
        return status;
    }

    const uint32_t monitorId = 0x49444401u + slotIdx;
    slots_[slotIdx].active = true;
    slots_[slotIdx].monitorId = monitorId;
    slots_[slotIdx].spec = spec;
    slots_[slotIdx].monitor = monitorCreateOut.MonitorObject;
    outMonitorId = monitorId;
    return STATUS_SUCCESS;
}

void AdapterContext::departMonitorLocked(MonitorSlot &slot)
{
    if (!slot.active || slot.monitor == nullptr) {
        slot = {};
        return;
    }

    auto *wrapper = getMonitorContextWrapper(slot.monitor);
    if (wrapper && wrapper->context) {
        wrapper->context->unassignSwapChain();
    }
    IddCxMonitorDeparture(slot.monitor);
    slot = {};
}

NTSTATUS AdapterContext::ensureMonitor(const YaoyingIddEnsureRequest &req,
                                       YaoyingIddEnsureResponse &resp)
{
    MonitorModeSpec spec;
    spec.width = std::clamp(req.width, kYaoyingIddMinWidth, kYaoyingIddMaxWidth);
    spec.height = std::clamp(req.height, kYaoyingIddMinHeight, kYaoyingIddMaxHeight);
    spec.refreshHz = std::clamp(req.refreshHz, kYaoyingIddMinRefreshHz, kYaoyingIddMaxRefreshHz);
    spec.scalePercent = std::clamp(req.scalePercent, 100u, 300u);

    std::lock_guard<std::mutex> lock(mutex_);
    if (!adapterReady_ || adapter_ == nullptr) {
        resp.monitorId = 0;
        resp.status = static_cast<uint32_t>(STATUS_DEVICE_NOT_READY);
        return STATUS_DEVICE_NOT_READY;
    }

    // 优先复用槽位 0（单会话虚拟扩展屏就地更新，绝不累计僵尸副屏）。
    auto &primarySlot = slots_[0];
    if (primarySlot.active &&
        primarySlot.spec.width == spec.width &&
        primarySlot.spec.height == spec.height &&
        primarySlot.spec.refreshHz == spec.refreshHz) {
        resp.monitorId = primarySlot.monitorId;
        resp.status = 0;
        return STATUS_SUCCESS;
    }

    if (primarySlot.active) {
        departMonitorLocked(primarySlot);
    }

    uint32_t monitorId = 0;
    const NTSTATUS status = createAndArriveMonitorLocked(0, spec, monitorId);
    resp.monitorId = NT_SUCCESS(status) ? monitorId : 0;
    resp.status = NT_SUCCESS(status) ? 0u : static_cast<uint32_t>(status);
    return status;
}

NTSTATUS AdapterContext::removeMonitor(uint32_t monitorId)
{
    std::lock_guard<std::mutex> lock(mutex_);
    if (monitorId == 0) {
        for (auto &slot : slots_) {
            departMonitorLocked(slot);
        }
        return STATUS_SUCCESS;
    }

    for (auto &slot : slots_) {
        if (slot.active && slot.monitorId == monitorId) {
            departMonitorLocked(slot);
            return STATUS_SUCCESS;
        }
    }
    return STATUS_SUCCESS;
}

YaoyingIddStatusResponse AdapterContext::queryStatus()
{
    std::lock_guard<std::mutex> lock(mutex_);
    YaoyingIddStatusResponse resp{};
    resp.driverVersion = kYaoyingIddDriverVersion;
    resp.maxMonitorCount = kYaoyingIddMaxMonitors;
    uint32_t count = 0;
    for (const auto &slot : slots_) {
        if (slot.active) {
            ++count;
        }
    }
    resp.activeMonitorCount = count;
    return resp;
}

void AdapterContext::removeAllMonitors()
{
    std::lock_guard<std::mutex> lock(mutex_);
    for (auto &slot : slots_) {
        departMonitorLocked(slot);
    }
}

} // namespace yaoying::idd

// ==================== WDF & IddCx C Callbacks ====================

extern "C" {

EVT_WDF_DRIVER_DEVICE_ADD EvtYaoyingDeviceAdd;
EVT_WDF_DEVICE_D0_ENTRY EvtYaoyingDeviceD0Entry;
EVT_WDF_DEVICE_D0_EXIT EvtYaoyingDeviceD0Exit;

EVT_IDD_CX_DEVICE_IO_CONTROL EvtYaoyingIoDeviceControl;
EVT_IDD_CX_ADAPTER_INIT_FINISHED EvtYaoyingAdapterInitFinished;
EVT_IDD_CX_ADAPTER_COMMIT_MODES EvtYaoyingAdapterCommitModes;
EVT_IDD_CX_PARSE_MONITOR_DESCRIPTION EvtYaoyingParseMonitorDescription;
EVT_IDD_CX_MONITOR_GET_DEFAULT_DESCRIPTION_MODES EvtYaoyingMonitorGetDefaultModes;
EVT_IDD_CX_MONITOR_QUERY_TARGET_MODES EvtYaoyingMonitorQueryTargetModes;
EVT_IDD_CX_MONITOR_ASSIGN_SWAPCHAIN EvtYaoyingMonitorAssignSwapChain;
EVT_IDD_CX_MONITOR_UNASSIGN_SWAPCHAIN EvtYaoyingMonitorUnassignSwapChain;

NTSTATUS DriverEntry(_In_ PDRIVER_OBJECT DriverObject,
                     _In_ PUNICODE_STRING RegistryPath)
{
    WDF_DRIVER_CONFIG config;
    WDF_DRIVER_CONFIG_INIT(&config, EvtYaoyingDeviceAdd);

    WDF_OBJECT_ATTRIBUTES attributes;
    WDF_OBJECT_ATTRIBUTES_INIT(&attributes);

    return WdfDriverCreate(DriverObject, RegistryPath, &attributes, &config, WDF_NO_HANDLE);
}

NTSTATUS EvtYaoyingDeviceAdd(_In_ WDFDRIVER Driver, _Inout_ PWDFDEVICE_INIT DeviceInit)
{
    UNREFERENCED_PARAMETER(Driver);

    WDF_PNPPOWER_EVENT_CALLBACKS pnpCallbacks;
    WDF_PNPPOWER_EVENT_CALLBACKS_INIT(&pnpCallbacks);
    pnpCallbacks.EvtDeviceD0Entry = EvtYaoyingDeviceD0Entry;
    pnpCallbacks.EvtDeviceD0Exit = EvtYaoyingDeviceD0Exit;
    WdfDeviceInitSetPnpPowerEventCallbacks(DeviceInit, &pnpCallbacks);

    IDD_CX_CLIENT_CONFIG iddConfig;
    IDD_CX_CLIENT_CONFIG_INIT(&iddConfig);
    iddConfig.EvtIddCxDeviceIoControl = EvtYaoyingIoDeviceControl;
    iddConfig.EvtIddCxAdapterInitFinished = EvtYaoyingAdapterInitFinished;
    iddConfig.EvtIddCxParseMonitorDescription = EvtYaoyingParseMonitorDescription;
    iddConfig.EvtIddCxMonitorGetDefaultDescriptionModes = EvtYaoyingMonitorGetDefaultModes;
    iddConfig.EvtIddCxMonitorQueryTargetModes = EvtYaoyingMonitorQueryTargetModes;
    iddConfig.EvtIddCxAdapterCommitModes = EvtYaoyingAdapterCommitModes;
    iddConfig.EvtIddCxMonitorAssignSwapChain = EvtYaoyingMonitorAssignSwapChain;
    iddConfig.EvtIddCxMonitorUnassignSwapChain = EvtYaoyingMonitorUnassignSwapChain;

    NTSTATUS status = IddCxDeviceInitConfig(DeviceInit, &iddConfig);
    if (!NT_SUCCESS(status)) {
        return status;
    }

    WDF_OBJECT_ATTRIBUTES deviceAttributes;
    WDF_OBJECT_ATTRIBUTES_INIT_CONTEXT_TYPE(&deviceAttributes, AdapterContextWrapper);
    deviceAttributes.EvtCleanupCallback = [](WDFOBJECT object) {
        auto *wrapper = getAdapterContextWrapper(object);
        if (wrapper) {
            wrapper->cleanup();
        }
    };

    WDFDEVICE device = nullptr;
    status = WdfDeviceCreate(&DeviceInit, &deviceAttributes, &device);
    if (!NT_SUCCESS(status)) {
        return status;
    }

    auto *wrapper = getAdapterContextWrapper(device);
    wrapper->context = new AdapterContext(device);

    status = IddCxDeviceInitialize(device);
    if (!NT_SUCCESS(status)) {
        return status;
    }

    // 暴露设备接口 GUID，供遥映桌面客户端通过 SetupDi + CreateFile + DeviceIoControl 通信。
    // 注意：IddCx 已托管默认 IO 队列，禁止再调用 WdfIoQueueCreate 创建默认队列，必须使用 EvtIddCxDeviceIoControl。
    status = WdfDeviceCreateDeviceInterface(device, &GUID_DEVINTERFACE_YAOYING_IDDCX, nullptr);
    return status;
}

NTSTATUS EvtYaoyingDeviceD0Entry(_In_ WDFDEVICE Device,
                                 _In_ WDF_POWER_DEVICE_STATE PreviousState)
{
    UNREFERENCED_PARAMETER(PreviousState);
    auto *wrapper = getAdapterContextWrapper(Device);
    if (!wrapper || !wrapper->context) {
        return STATUS_INVALID_DEVICE_STATE;
    }
    return wrapper->context->initAdapterAsync();
}

NTSTATUS EvtYaoyingDeviceD0Exit(_In_ WDFDEVICE Device,
                                _In_ WDF_POWER_DEVICE_STATE TargetState)
{
    UNREFERENCED_PARAMETER(TargetState);
    auto *wrapper = getAdapterContextWrapper(Device);
    if (wrapper && wrapper->context) {
        wrapper->context->removeAllMonitors();
    }
    return STATUS_SUCCESS;
}

VOID EvtYaoyingIoDeviceControl(_In_ WDFDEVICE Device,
                               _In_ WDFREQUEST Request,
                               _In_ size_t OutputBufferLength,
                               _In_ size_t InputBufferLength,
                               _In_ ULONG IoControlCode)
{
    auto *wrapper = getAdapterContextWrapper(Device);
    if (!wrapper || !wrapper->context) {
        WdfRequestComplete(Request, STATUS_INVALID_DEVICE_STATE);
        return;
    }

    NTSTATUS status = STATUS_INVALID_DEVICE_REQUEST;
    size_t bytesWritten = 0;

    switch (IoControlCode) {
    case kIoctlYaoyingIddEnsureMonitor: {
        if (InputBufferLength < sizeof(YaoyingIddEnsureRequest) ||
            OutputBufferLength < sizeof(YaoyingIddEnsureResponse)) {
            status = STATUS_BUFFER_TOO_SMALL;
            break;
        }
        YaoyingIddEnsureRequest *reqBuf = nullptr;
        YaoyingIddEnsureResponse *respBuf = nullptr;
        status = WdfRequestRetrieveInputBuffer(Request, sizeof(YaoyingIddEnsureRequest),
                                               reinterpret_cast<PVOID *>(&reqBuf), nullptr);
        if (!NT_SUCCESS(status)) {
            break;
        }
        status = WdfRequestRetrieveOutputBuffer(Request, sizeof(YaoyingIddEnsureResponse),
                                                reinterpret_cast<PVOID *>(&respBuf), nullptr);
        if (!NT_SUCCESS(status)) {
            break;
        }
        (void)wrapper->context->ensureMonitor(*reqBuf, *respBuf);
        bytesWritten = sizeof(YaoyingIddEnsureResponse);
        status = STATUS_SUCCESS;
        break;
    }
    case kIoctlYaoyingIddRemoveMonitor: {
        uint32_t monitorId = 0;
        if (InputBufferLength >= sizeof(uint32_t)) {
            uint32_t *inBuf = nullptr;
            status = WdfRequestRetrieveInputBuffer(Request, sizeof(uint32_t),
                                                   reinterpret_cast<PVOID *>(&inBuf), nullptr);
            if (!NT_SUCCESS(status)) {
                break;
            }
            monitorId = *inBuf;
        }
        status = wrapper->context->removeMonitor(monitorId);
        break;
    }
    case kIoctlYaoyingIddQueryStatus: {
        if (OutputBufferLength < sizeof(YaoyingIddStatusResponse)) {
            status = STATUS_BUFFER_TOO_SMALL;
            break;
        }
        YaoyingIddStatusResponse *respBuf = nullptr;
        status = WdfRequestRetrieveOutputBuffer(Request, sizeof(YaoyingIddStatusResponse),
                                                reinterpret_cast<PVOID *>(&respBuf), nullptr);
        if (!NT_SUCCESS(status)) {
            break;
        }
        *respBuf = wrapper->context->queryStatus();
        bytesWritten = sizeof(YaoyingIddStatusResponse);
        status = STATUS_SUCCESS;
        break;
    }
    default:
        status = STATUS_INVALID_DEVICE_REQUEST;
        break;
    }

    WdfRequestCompleteWithInformation(Request, status, bytesWritten);
}

NTSTATUS EvtYaoyingAdapterInitFinished(_In_ IDDCX_ADAPTER AdapterObject,
                                       _In_ const IDARG_IN_ADAPTER_INIT_FINISHED *pInArgs)
{
    auto *objCtx = getAdapterObjectContext(AdapterObject);
    AdapterContext *ctx = (objCtx && objCtx->context) ? objCtx->context : adapterRegistry().latestInstance();
    if (ctx) {
        if (objCtx) {
            objCtx->context = ctx;
        }
        ctx->onAdapterInitFinished(AdapterObject, pInArgs->AdapterInitStatus);
    }
    return STATUS_SUCCESS;
}

NTSTATUS EvtYaoyingAdapterCommitModes(_In_ IDDCX_ADAPTER AdapterObject,
                                      _In_ const IDARG_IN_COMMITMODES *pInArgs)
{
    UNREFERENCED_PARAMETER(AdapterObject);
    UNREFERENCED_PARAMETER(pInArgs);
    return STATUS_SUCCESS;
}

NTSTATUS EvtYaoyingParseMonitorDescription(_In_ const IDARG_IN_PARSEMONITORDESCRIPTION *pInArgs,
                                           _Out_ IDARG_OUT_PARSEMONITORDESCRIPTION *pOutArgs)
{
    // 返回标准候选模式列表，首选模式位于索引 0。
    MonitorModeSpec preferred{1920, 1080, 60, 100};
    if (pInArgs->MonitorDescription.DataSize >= 72 && pInArgs->MonitorDescription.pData != nullptr) {
        const auto *edid = static_cast<const uint8_t *>(pInArgs->MonitorDescription.pData);
        const uint8_t *dtd = edid + 54;
        const uint32_t w = static_cast<uint32_t>(dtd[2]) | (static_cast<uint32_t>(dtd[4] & 0xF0u) << 4);
        const uint32_t h = static_cast<uint32_t>(dtd[5]) | (static_cast<uint32_t>(dtd[7] & 0xF0u) << 4);
        if (w >= kYaoyingIddMinWidth && h >= kYaoyingIddMinHeight) {
            preferred.width = w;
            preferred.height = h;
        }
    }

    const auto modes = buildCandidateModes(preferred);
    pOutArgs->MonitorModeBufferOutputCount = static_cast<UINT>(modes.size());
    pOutArgs->PreferredMonitorModeIdx = 0;

    if (pInArgs->MonitorModeBufferInputCount < modes.size()) {
        return (pInArgs->MonitorModeBufferInputCount > 0) ? STATUS_BUFFER_TOO_SMALL : STATUS_SUCCESS;
    }

    for (size_t i = 0; i < modes.size(); ++i) {
        pInArgs->pMonitorModes[i] = createMonitorMode(
            modes[i].width, modes[i].height, modes[i].refreshHz, IDDCX_MONITOR_MODE_ORIGIN_MONITORDESCRIPTOR);
    }
    return STATUS_SUCCESS;
}

NTSTATUS EvtYaoyingMonitorGetDefaultModes(_In_ IDDCX_MONITOR MonitorObject,
                                          _In_ const IDARG_IN_GETDEFAULTDESCRIPTIONMODES *pInArgs,
                                          _Out_ IDARG_OUT_GETDEFAULTDESCRIPTIONMODES *pOutArgs)
{
    auto *wrapper = getMonitorContextWrapper(MonitorObject);
    const MonitorModeSpec preferred = (wrapper && wrapper->context)
        ? wrapper->context->modeSpec()
        : MonitorModeSpec{1920, 1080, 60, 100};

    const auto modes = buildCandidateModes(preferred);
    pOutArgs->DefaultMonitorModeBufferOutputCount = static_cast<UINT>(modes.size());
    pOutArgs->PreferredMonitorModeIdx = 0;

    if (pInArgs->DefaultMonitorModeBufferInputCount == 0) {
        return STATUS_SUCCESS;
    }
    if (pInArgs->DefaultMonitorModeBufferInputCount < modes.size()) {
        return STATUS_BUFFER_TOO_SMALL;
    }

    for (size_t i = 0; i < modes.size(); ++i) {
        pInArgs->pDefaultMonitorModes[i] = createMonitorMode(
            modes[i].width, modes[i].height, modes[i].refreshHz, IDDCX_MONITOR_MODE_ORIGIN_DRIVER);
    }
    return STATUS_SUCCESS;
}

NTSTATUS EvtYaoyingMonitorQueryTargetModes(_In_ IDDCX_MONITOR MonitorObject,
                                           _In_ const IDARG_IN_QUERYTARGETMODES *pInArgs,
                                           _Out_ IDARG_OUT_QUERYTARGETMODES *pOutArgs)
{
    auto *wrapper = getMonitorContextWrapper(MonitorObject);
    const MonitorModeSpec preferred = (wrapper && wrapper->context)
        ? wrapper->context->modeSpec()
        : MonitorModeSpec{1920, 1080, 60, 100};

    const auto modes = buildCandidateModes(preferred);
    pOutArgs->TargetModeBufferOutputCount = static_cast<UINT>(modes.size());

    if (pInArgs->TargetModeBufferInputCount >= modes.size()) {
        for (size_t i = 0; i < modes.size(); ++i) {
            pInArgs->pTargetModes[i] = createTargetMode(modes[i].width, modes[i].height, modes[i].refreshHz);
        }
    }
    return STATUS_SUCCESS;
}

NTSTATUS EvtYaoyingMonitorAssignSwapChain(_In_ IDDCX_MONITOR MonitorObject,
                                          _In_ const IDARG_IN_SETSWAPCHAIN *pInArgs)
{
    auto *wrapper = getMonitorContextWrapper(MonitorObject);
    if (!wrapper || !wrapper->context) {
        return STATUS_INVALID_DEVICE_STATE;
    }
    wrapper->context->assignSwapChain(pInArgs->hSwapChain,
                                      pInArgs->RenderAdapterLuid,
                                      pInArgs->hNextSurfaceAvailable);
    return STATUS_SUCCESS;
}

NTSTATUS EvtYaoyingMonitorUnassignSwapChain(_In_ IDDCX_MONITOR MonitorObject)
{
    auto *wrapper = getMonitorContextWrapper(MonitorObject);
    if (wrapper && wrapper->context) {
        wrapper->context->unassignSwapChain();
    }
    return STATUS_SUCCESS;
}

} // extern "C"
