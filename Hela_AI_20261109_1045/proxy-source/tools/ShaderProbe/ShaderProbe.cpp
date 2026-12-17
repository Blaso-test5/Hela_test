#include <windows.h>
#include <d3d11.h>
#include <dxgi1_2.h>

#include <algorithm>
#include <cstdint>
#include <cwctype>
#include <fstream>
#include <iostream>
#include <iterator>
#include <string>
#include <vector>

namespace {

struct ShaderInfo {
    const char* stage;
    UINT major;
    UINT minor;
};

struct ShaderBytecode {
    ShaderInfo info{};
    bool found = false;
};

std::wstring Lower(std::wstring value) {
    std::transform(value.begin(), value.end(), value.begin(),
        [](wchar_t ch) { return static_cast<wchar_t>(towlower(ch)); });
    return value;
}

std::string JsonEscape(const std::string& value) {
    std::string escaped;
    for (unsigned char ch : value) {
        switch (ch) {
        case '"': escaped += "\\\""; break;
        case '\\': escaped += "\\\\"; break;
        case '\n': escaped += "\\n"; break;
        case '\r': escaped += "\\r"; break;
        case '\t': escaped += "\\t"; break;
        default:
            if (ch < 0x20) {
                constexpr char hex[] = "0123456789abcdef";
                escaped += "\\u00";
                escaped += hex[ch >> 4];
                escaped += hex[ch & 0x0f];
            } else {
                escaped += static_cast<char>(ch);
            }
        }
    }
    return escaped;
}

uint32_t ReadU32(const std::vector<uint8_t>& bytes, size_t offset) {
    return static_cast<uint32_t>(bytes[offset]) |
        (static_cast<uint32_t>(bytes[offset + 1]) << 8) |
        (static_cast<uint32_t>(bytes[offset + 2]) << 16) |
        (static_cast<uint32_t>(bytes[offset + 3]) << 24);
}

bool ParseShaderBytecode(const std::vector<uint8_t>& bytes, ShaderBytecode& result,
                         std::string& error) {
    if (bytes.size() < 32 || bytes[0] != 'D' || bytes[1] != 'X' ||
        bytes[2] != 'B' || bytes[3] != 'C') {
        error = "not a DXBC container";
        return false;
    }

    const uint32_t declaredSize = ReadU32(bytes, 24);
    const uint32_t chunkCount = ReadU32(bytes, 28);
    if (declaredSize != bytes.size() || chunkCount > 128 ||
        32ull + static_cast<uint64_t>(chunkCount) * 4 > bytes.size()) {
        error = "invalid DXBC size or chunk table";
        return false;
    }

    for (uint32_t i = 0; i < chunkCount; ++i) {
        const size_t offset = ReadU32(bytes, 32 + static_cast<size_t>(i) * 4);
        if (offset > bytes.size() || bytes.size() - offset < 8) {
            error = "DXBC chunk offset is out of bounds";
            return false;
        }

        const bool shaderChunk =
            (bytes[offset] == 'S' && bytes[offset + 1] == 'H' &&
             bytes[offset + 2] == 'D' && bytes[offset + 3] == 'R') ||
            (bytes[offset] == 'S' && bytes[offset + 1] == 'H' &&
             bytes[offset + 2] == 'E' && bytes[offset + 3] == 'X');
        const uint32_t chunkSize = ReadU32(bytes, offset + 4);
        if (chunkSize > bytes.size() - offset - 8) {
            error = "DXBC chunk size is out of bounds";
            return false;
        }
        if (!shaderChunk) continue;
        if (result.found || chunkSize < 4) {
            error = "missing or ambiguous shader program chunk";
            return false;
        }

        const uint32_t token = ReadU32(bytes, offset + 8);
        const UINT shaderType = token >> 16;
        switch (shaderType) {
        case 0: result.info.stage = "PS"; break;
        case 1: result.info.stage = "VS"; break;
        case 2: result.info.stage = "GS"; break;
        case 3: result.info.stage = "HS"; break;
        case 4: result.info.stage = "DS"; break;
        case 5: result.info.stage = "CS"; break;
        default:
            error = "DXBC shader stage is not supported by D3D11";
            return false;
        }
        result.info.major = (token >> 4) & 0x0f;
        result.info.minor = token & 0x0f;
        result.found = true;
    }

    if (!result.found) {
        error = "DXBC container has no SHDR/SHEX chunk";
        return false;
    }
    return true;
}

HRESULT CreateD3D11Device(IDXGIAdapter1* adapter, ID3D11Device** device,
                          ID3D11DeviceContext** context, D3D_FEATURE_LEVEL* featureLevel) {
    const D3D_FEATURE_LEVEL featureLevels[] = {
        D3D_FEATURE_LEVEL_11_1,
        D3D_FEATURE_LEVEL_11_0
    };
    HRESULT hr = D3D11CreateDevice(adapter, D3D_DRIVER_TYPE_UNKNOWN, nullptr, 0,
        featureLevels, ARRAYSIZE(featureLevels), D3D11_SDK_VERSION,
        device, featureLevel, context);
    if (hr == E_INVALIDARG) {
        hr = D3D11CreateDevice(adapter, D3D_DRIVER_TYPE_UNKNOWN, nullptr, 0,
            featureLevels + 1, 1, D3D11_SDK_VERSION,
            device, featureLevel, context);
    }
    return hr;
}

HRESULT ProbeShader(ID3D11Device* device, const ShaderInfo& info,
                    const std::vector<uint8_t>& bytes) {
    const void* code = bytes.data();
    const SIZE_T size = bytes.size();
    switch (info.stage[0]) {
    case 'V': {
        ID3D11VertexShader* shader = nullptr;
        const HRESULT hr = device->CreateVertexShader(code, size, nullptr, &shader);
        if (shader) shader->Release();
        return hr;
    }
    case 'P': {
        ID3D11PixelShader* shader = nullptr;
        const HRESULT hr = device->CreatePixelShader(code, size, nullptr, &shader);
        if (shader) shader->Release();
        return hr;
    }
    case 'G': {
        ID3D11GeometryShader* shader = nullptr;
        const HRESULT hr = device->CreateGeometryShader(code, size, nullptr, &shader);
        if (shader) shader->Release();
        return hr;
    }
    case 'H': {
        ID3D11HullShader* shader = nullptr;
        const HRESULT hr = device->CreateHullShader(code, size, nullptr, &shader);
        if (shader) shader->Release();
        return hr;
    }
    case 'D': {
        ID3D11DomainShader* shader = nullptr;
        const HRESULT hr = device->CreateDomainShader(code, size, nullptr, &shader);
        if (shader) shader->Release();
        return hr;
    }
    case 'C': {
        ID3D11ComputeShader* shader = nullptr;
        const HRESULT hr = device->CreateComputeShader(code, size, nullptr, &shader);
        if (shader) shader->Release();
        return hr;
    }
    default:
        return E_NOTIMPL;
    }
}

void PrintAdapter(const DXGI_ADAPTER_DESC1& desc, UINT index) {
    std::wcout << L"ADAPTER index=" << index
        << L" vendor=0x" << std::hex << desc.VendorId
        << L" device=0x" << desc.DeviceId << std::dec
        << L" software=" << ((desc.Flags & DXGI_ADAPTER_FLAG_SOFTWARE) ? L"true" : L"false")
        << L" name=\"" << desc.Description << L"\"\n";
}

bool ReadAdapterName(const char* input, std::wstring& output) {
    const int required = MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS,
        input, -1, nullptr, 0);
    if (!required) return false;
    std::vector<wchar_t> buffer(static_cast<size_t>(required));
    if (!MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS,
            input, -1, buffer.data(), required)) return false;
    output.assign(buffer.data());
    return true;
}

} // namespace

int main(int argc, char** argv) {
    std::wstring adapterNeedle = L"GTX 950M";
    bool listAdapters = false;
    std::vector<std::string> files;
    for (int i = 1; i < argc; ++i) {
        const std::string argument = argv[i];
        if (argument == "--list-adapters") {
            listAdapters = true;
        } else if (argument == "--adapter-name" && i + 1 < argc) {
            if (!ReadAdapterName(argv[++i], adapterNeedle)) {
                std::cerr << "invalid UTF-8 adapter name\n";
                return 2;
            }
        } else if (argument == "--help") {
            std::cout << "Usage: hela_shader_probe [--adapter-name substring] "
                         "[--list-adapters] shader.cso [...]\n";
            return 0;
        } else {
            files.push_back(argument);
        }
    }

    IDXGIFactory1* factory = nullptr;
    HRESULT hr = CreateDXGIFactory1(__uuidof(IDXGIFactory1),
        reinterpret_cast<void**>(&factory));
    if (FAILED(hr)) {
        std::cerr << "CreateDXGIFactory1 failed: 0x" << std::hex
            << static_cast<unsigned long>(hr) << "\n";
        return 2;
    }

    IDXGIAdapter1* selectedAdapter = nullptr;
    UINT matches = 0;
    for (UINT index = 0;; ++index) {
        IDXGIAdapter1* adapter = nullptr;
        hr = factory->EnumAdapters1(index, &adapter);
        if (hr == DXGI_ERROR_NOT_FOUND) break;
        if (FAILED(hr)) {
            std::cerr << "EnumAdapters1 failed: 0x" << std::hex
                << static_cast<unsigned long>(hr) << "\n";
            if (selectedAdapter) selectedAdapter->Release();
            factory->Release();
            return 2;
        }
        DXGI_ADAPTER_DESC1 desc{};
        hr = adapter->GetDesc1(&desc);
        if (FAILED(hr)) {
            adapter->Release();
            continue;
        }
        if (listAdapters) PrintAdapter(desc, index);
        if (!(desc.Flags & DXGI_ADAPTER_FLAG_SOFTWARE) &&
            Lower(desc.Description).find(Lower(adapterNeedle)) != std::wstring::npos) {
            ++matches;
            if (!selectedAdapter) selectedAdapter = adapter;
            else adapter->Release();
        } else {
            adapter->Release();
        }
    }
    factory->Release();

    if (matches != 1) {
        std::cerr << "expected exactly one hardware adapter matching \"";
        std::wcerr << adapterNeedle << L"\", found " << matches << L"\n";
        if (selectedAdapter) selectedAdapter->Release();
        return 2;
    }
    if (files.empty()) {
        if (!listAdapters) {
            std::cerr << "no shader files supplied; use --help\n";
            selectedAdapter->Release();
            return 2;
        }
        selectedAdapter->Release();
        return 0;
    }

    ID3D11Device* device = nullptr;
    ID3D11DeviceContext* context = nullptr;
    D3D_FEATURE_LEVEL featureLevel{};
    hr = CreateD3D11Device(selectedAdapter, &device, &context, &featureLevel);
    DXGI_ADAPTER_DESC1 selectedDesc{};
    selectedAdapter->GetDesc1(&selectedDesc);
    selectedAdapter->Release();
    if (FAILED(hr)) {
        std::cerr << "D3D11CreateDevice failed on selected adapter: 0x" << std::hex
            << static_cast<unsigned long>(hr) << "\n";
        return 2;
    }
    if (featureLevel < D3D_FEATURE_LEVEL_11_0) {
        std::cerr << "selected adapter returned feature level below 11_0\n";
        context->Release();
        device->Release();
        return 2;
    }

    std::wcerr << L"DEVICE adapter=\"" << selectedDesc.Description
        << L"\" vendor=0x" << std::hex << selectedDesc.VendorId
        << L" device=0x" << selectedDesc.DeviceId << L" feature_level=0x"
        << static_cast<UINT>(featureLevel) << std::dec << L"\n";

    bool hadReadFailure = false;
    for (const std::string& file : files) {
        std::ifstream input(file, std::ios::binary);
        if (!input) {
            std::cerr << "failed opening file: " << file << "\n";
            hadReadFailure = true;
            continue;
        }
        std::vector<uint8_t> bytes((std::istreambuf_iterator<char>(input)),
            std::istreambuf_iterator<char>());
        if (input.bad()) {
            std::cerr << "failed reading file: " << file << "\n";
            hadReadFailure = true;
            continue;
        }

        ShaderBytecode shader{};
        std::string parseError;
        if (!ParseShaderBytecode(bytes, shader, parseError)) {
            std::cout << "{\"path\":\"" << JsonEscape(file)
                << "\",\"accepted\":false,\"error\":\""
                << JsonEscape(parseError) << "\"}\n";
            continue;
        }

        hr = ProbeShader(device, shader.info, bytes);
        std::cout << "{\"path\":\"" << JsonEscape(file)
            << "\",\"stage\":\"" << shader.info.stage
            << "\",\"shader_model\":\"" << shader.info.major << "_"
            << shader.info.minor << "\",\"size\":" << bytes.size()
            << ",\"hr\":\"0x" << std::hex << std::uppercase
            << static_cast<unsigned long>(hr) << std::dec
            << "\",\"accepted\":" << (SUCCEEDED(hr) ? "true" : "false")
            << "}\n";
    }

    context->Release();
    device->Release();
    return hadReadFailure ? 1 : 0;
}
