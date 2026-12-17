#include "types.h"
#include "bridge.h"

namespace {

Device* GetDevice(IUnknown* source) {
    if (auto* queue = dynamic_cast<CommandQueue*>(source)) return queue->dev;
    return dynamic_cast<Device*>(source);
}

}

extern "C" HRESULT WINAPI D3D12On11GetD3D11Device(IUnknown* source, ID3D11Device** out) {
    if (!out) return E_POINTER;
    *out = nullptr;
    Device* device = GetDevice(source);
    if (!device || !device->d11) return E_INVALIDARG;
    device->d11->AddRef();
    *out = device->d11.Get();
    return S_OK;
}

extern "C" HRESULT WINAPI D3D12On11GetWrappedDevice(IUnknown* source, REFIID riid, void** out) {
    if (!out) return E_POINTER;
    *out = nullptr;
    Device* device = GetDevice(source);
    return device ? device->QueryInterface(riid, out) : E_INVALIDARG;
}

extern "C" HRESULT WINAPI D3D12On11WrapBackbuffer(IUnknown* source, ID3D11Texture2D* texture,
    REFIID riid, void** out) {
    Log("[BACKBUFFER] WrapBackbuffer called source=%p texture=%p riid=%08lx-%04x-%04x-%02x%02x-%02x%02x%02x%02x",
        source, texture, riid.Data1, static_cast<unsigned int>(riid.Data2),
        static_cast<unsigned int>(riid.Data3),
        static_cast<unsigned int>(riid.Data4[0]), static_cast<unsigned int>(riid.Data4[1]),
        static_cast<unsigned int>(riid.Data4[2]), static_cast<unsigned int>(riid.Data4[3]),
        static_cast<unsigned int>(riid.Data4[4]), static_cast<unsigned int>(riid.Data4[5]));
    if (!out) {
        Log("[BACKBUFFER] WrapBackbuffer rejected null output pointer");
        return E_POINTER;
    }
    *out = nullptr;
    Device* device = GetDevice(source);
    if (!device || !texture) {
        Log("[BACKBUFFER] WrapBackbuffer rejected device=%p texture=%p", device, texture);
        return E_INVALIDARG;
    }

    D3D11_TEXTURE2D_DESC nativeDesc{};
    texture->GetDesc(&nativeDesc);
    Log("[BACKBUFFER] Native texture desc width=%u height=%u format=%u bind-flags=0x%x array=%u mips=%u samples=%u/%u",
        nativeDesc.Width, nativeDesc.Height, nativeDesc.Format, nativeDesc.BindFlags,
        nativeDesc.ArraySize, nativeDesc.MipLevels, nativeDesc.SampleDesc.Count,
        nativeDesc.SampleDesc.Quality);
    auto* resource = new (std::nothrow) Resource(device);
    if (!resource) {
        Log("[BACKBUFFER] WrapBackbuffer failed to allocate resource");
        return E_OUTOFMEMORY;
    }
    resource->desc.Dimension = D3D12_RESOURCE_DIMENSION_TEXTURE2D;
    resource->desc.Width = nativeDesc.Width;
    resource->desc.Height = nativeDesc.Height;
    resource->desc.DepthOrArraySize = static_cast<UINT16>(nativeDesc.ArraySize);
    resource->desc.MipLevels = static_cast<UINT16>(nativeDesc.MipLevels);
    resource->desc.Format = nativeDesc.Format;
    resource->desc.SampleDesc = nativeDesc.SampleDesc;
    resource->desc.Layout = D3D12_TEXTURE_LAYOUT_UNKNOWN;
    if (nativeDesc.BindFlags & D3D11_BIND_RENDER_TARGET)
        resource->desc.Flags |= D3D12_RESOURCE_FLAG_ALLOW_RENDER_TARGET;
    if (nativeDesc.BindFlags & D3D11_BIND_DEPTH_STENCIL)
        resource->desc.Flags |= D3D12_RESOURCE_FLAG_ALLOW_DEPTH_STENCIL;
    if (nativeDesc.BindFlags & D3D11_BIND_UNORDERED_ACCESS)
        resource->desc.Flags |= D3D12_RESOURCE_FLAG_ALLOW_UNORDERED_ACCESS;
    resource->hp.Type = D3D12_HEAP_TYPE_DEFAULT;
    resource->hp.CreationNodeMask = resource->hp.VisibleNodeMask = 1;
    resource->backbuffer = true;
    Log("[BACKBUFFER] Resource flagged as backbuffer res=%p texture=%p", resource, texture);
    ID3D11Resource* base = nullptr;
    HRESULT result = texture->QueryInterface(__uuidof(ID3D11Resource), reinterpret_cast<void**>(&base));
    if (FAILED(result)) {
        Log("[BACKBUFFER] QueryInterface ID3D11Resource failed hr=0x%08lx", result);
        resource->Release();
        return result;
    }
    resource->tex = Ptr<ID3D11Resource>::Attach(base);
    Log("[RESOURCE_CREATE] id=%llu src=backbuffer raw=%p dim=%u width=%llu height=%u "
        "depth_or_array=%u mips=%u format=%u sample_count=%u sample_quality=%u "
        "layout=%u flags=0x%x heap_type=%u heap_flags=0x%x tiled=%u",
        static_cast<unsigned long long>(resource->logicalId), resource->Raw(),
        static_cast<unsigned int>(resource->desc.Dimension),
        static_cast<unsigned long long>(resource->desc.Width),
        static_cast<unsigned int>(resource->desc.Height),
        static_cast<unsigned int>(resource->desc.DepthOrArraySize),
        static_cast<unsigned int>(resource->desc.MipLevels),
        static_cast<unsigned int>(resource->desc.Format),
        static_cast<unsigned int>(resource->desc.SampleDesc.Count),
        static_cast<unsigned int>(resource->desc.SampleDesc.Quality),
        static_cast<unsigned int>(resource->desc.Layout),
        static_cast<unsigned int>(resource->desc.Flags),
        static_cast<unsigned int>(resource->heap),
        static_cast<unsigned int>(resource->hflags), resource->tiled ? 1u : 0u);
    {
        std::lock_guard<std::mutex> lock(device->swapLock);
        device->backbuffers.insert(resource);
    }
    result = resource->QueryInterface(riid, out);
    resource->Release();
    Log("[BACKBUFFER] WrapBackbuffer completed hr=0x%08lx resource=%p", result, *out);
    return result;
}

extern "C" void WINAPI D3D12On11ReleaseBackbufferViews(IUnknown* source) {
    if (Device* device = GetDevice(source)) device->ReleaseBackbufferViews();
}

extern "C" void WINAPI D3D12On11Flush(IUnknown* source) {
    if (Device* device = GetDevice(source)) {
        std::lock_guard<std::recursive_mutex> lock(device->ctxLock);
        if (device->ctx) device->ctx->Flush();
    }
}

extern "C" void WINAPI D3D12On11DumpBackbufferSourceHistory(UINT64 readbackPresentCount) {
    DumpBackbufferSourceHistory(readbackPresentCount);
}

extern "C" void WINAPI D3D12On11DumpRecentShaderUseEvents(UINT64 readbackPresentCount) {
    DumpRecentShaderUseEvents(readbackPresentCount);
}
