// Review 2026-12-26, area stoter: two of stochastic lighting's shaders on the GPU (WARP with BR_GPU_TESTS_WARP=1), one small
// dispatch at a time. Modelled on BasicRenderer/tests/RenderingModuleGpuTests.cpp (terrain-reset).
//   F2  StochasticTraceArgsCS writes a dispatch of more than 65535 groups for a ray count a 4K frame reaches. The test reads the
//       arguments and never dispatches with them.
//   F3  StochasticTemporalSequence has 16 values left after about a million frames.
// Returns 0 pass, 1 bug, 2 broken control or setup.
#include <algorithm>
#include <array>
#include <cmath>
#include <cstdint>
#include <cstdio>
#include <cstring>
#include <set>
#include <string>
#include <vector>

#include "SlabGpuHarness.h"

#include <ORGStochasticDI/RootConstants/stochasticLightingRootConstants.h>

namespace {

using slab_gpu_test::Check;
using slab_gpu_test::ComPtr;
using slab_gpu_test::Require;

constexpr uint32_t kRootConstants = 48; // MiscUintRootConstants (orgModuleAbi.hlsli)
using Constants = std::array<uint32_t, kRootConstants>;

// The module ABI's b4 constants, a directly indexed heap, and CPU-visible buffers the shaders write.
class Gpu {
public:
	Gpu() {
		bool isWarp = false;
		device = slab_gpu_test::TestDevice(isWarp);
		D3D12_ROOT_PARAMETER1 constants{};
		constants.ParameterType = D3D12_ROOT_PARAMETER_TYPE_32BIT_CONSTANTS;
		constants.Constants = { 4, 0, kRootConstants };
		D3D12_VERSIONED_ROOT_SIGNATURE_DESC desc{};
		desc.Version = D3D_ROOT_SIGNATURE_VERSION_1_1;
		desc.Desc_1_1 = { 1, &constants, 0, nullptr, D3D12_ROOT_SIGNATURE_FLAG_CBV_SRV_UAV_HEAP_DIRECTLY_INDEXED };
		ComPtr<ID3DBlob> blob, errors;
		Check(D3D12SerializeVersionedRootSignature(&desc, &blob, &errors), "root signature");
		Check(device->CreateRootSignature(0, blob->GetBufferPointer(), blob->GetBufferSize(), IID_PPV_ARGS(&root)), "root");
		D3D12_DESCRIPTOR_HEAP_DESC heapDesc{ D3D12_DESCRIPTOR_HEAP_TYPE_CBV_SRV_UAV, 8, D3D12_DESCRIPTOR_HEAP_FLAG_SHADER_VISIBLE, 0 };
		Check(device->CreateDescriptorHeap(&heapDesc, IID_PPV_ARGS(&heap)), "descriptor heap");
		Check(device->CreateFence(0, D3D12_FENCE_FLAG_NONE, IID_PPV_ARGS(&fence)), "fence");
	}

	ComPtr<ID3D12PipelineState> Pipeline(const std::vector<uint8_t>& shader) const {
		D3D12_COMPUTE_PIPELINE_STATE_DESC desc{};
		desc.pRootSignature = root.Get();
		desc.CS = { shader.data(), shader.size() };
		ComPtr<ID3D12PipelineState> pipeline;
		Check(device->CreateComputePipelineState(&desc, IID_PPV_ARGS(&pipeline)), "pipeline");
		return pipeline;
	}

	// `count` zeroed 32-bit words with a structured UAV at heap index `slot`.
	uint32_t* Words(uint32_t slot, uint32_t count) {
		D3D12_HEAP_PROPERTIES properties{};
		properties.Type = D3D12_HEAP_TYPE_CUSTOM;
		properties.CPUPageProperty = D3D12_CPU_PAGE_PROPERTY_WRITE_BACK;
		properties.MemoryPoolPreference = D3D12_MEMORY_POOL_L0;
		D3D12_RESOURCE_DESC desc{};
		desc.Dimension = D3D12_RESOURCE_DIMENSION_BUFFER;
		desc.Width = uint64_t{ count } * 4u;
		desc.Height = 1;
		desc.DepthOrArraySize = 1;
		desc.MipLevels = 1;
		desc.SampleDesc.Count = 1;
		desc.Layout = D3D12_TEXTURE_LAYOUT_ROW_MAJOR;
		desc.Flags = D3D12_RESOURCE_FLAG_ALLOW_UNORDERED_ACCESS;
		ComPtr<ID3D12Resource> resource;
		Check(device->CreateCommittedResource(&properties, D3D12_HEAP_FLAG_NONE, &desc, D3D12_RESOURCE_STATE_COMMON, nullptr, IID_PPV_ARGS(&resource)), "buffer");
		void* memory = nullptr;
		Check(resource->Map(0, nullptr, &memory), "map buffer");
		std::memset(memory, 0, size_t{ count } * 4u);
		D3D12_UNORDERED_ACCESS_VIEW_DESC view{};
		view.ViewDimension = D3D12_UAV_DIMENSION_BUFFER;
		view.Buffer.NumElements = count;
		view.Buffer.StructureByteStride = 4;
		D3D12_CPU_DESCRIPTOR_HANDLE handle = heap->GetCPUDescriptorHandleForHeapStart();
		handle.ptr += size_t{ slot } * device->GetDescriptorHandleIncrementSize(D3D12_DESCRIPTOR_HEAP_TYPE_CBV_SRV_UAV);
		device->CreateUnorderedAccessView(resource.Get(), nullptr, &view, handle);
		buffers.push_back(resource);
		return static_cast<uint32_t*>(memory);
	}

	void Dispatch(ID3D12PipelineState* pipeline, const Constants& constants, uint32_t x, uint32_t y) {
		ComPtr<ID3D12CommandAllocator> allocator;
		Check(device->CreateCommandAllocator(D3D12_COMMAND_LIST_TYPE_COMPUTE, IID_PPV_ARGS(&allocator)), "allocator");
		ComPtr<ID3D12GraphicsCommandList> list;
		Check(device->CreateCommandList(0, D3D12_COMMAND_LIST_TYPE_COMPUTE, allocator.Get(), nullptr, IID_PPV_ARGS(&list)), "list");
		ID3D12DescriptorHeap* heaps[] = { heap.Get() };
		list->SetDescriptorHeaps(1, heaps);
		list->SetComputeRootSignature(root.Get());
		list->SetPipelineState(pipeline);
		list->SetComputeRoot32BitConstants(0, kRootConstants, constants.data(), 0);
		list->Dispatch(x, y, 1);
		Check(list->Close(), "close");
		ID3D12CommandQueue* const queue = slab_gpu_test::TestQueue(device);
		ID3D12CommandList* lists[] = { list.Get() };
		queue->ExecuteCommandLists(1, lists);
		Check(queue->Signal(fence.Get(), ++fenceValue), "signal");
		HANDLE event = CreateEventW(nullptr, FALSE, FALSE, nullptr);
		Check(fence->SetEventOnCompletion(fenceValue, event), "event");
		if (WaitForSingleObject(event, 45000) != WAIT_OBJECT_0) {
			std::fputs("GPU work did not finish within 45 s\n", stderr);
			std::fflush(stderr);
			std::_Exit(2);
		}
		CloseHandle(event);
		Check(device->GetDeviceRemovedReason(), "device removed");
	}

private:
	ID3D12Device* device = nullptr;
	ComPtr<ID3D12RootSignature> root;
	ComPtr<ID3D12DescriptorHeap> heap;
	ComPtr<ID3D12Fence> fence;
	uint64_t fenceValue = 0;
	std::vector<ComPtr<ID3D12Resource>> buffers;
};

ComPtr<ID3D12PipelineState> Compile(Gpu& gpu, const wchar_t* file, const std::vector<std::wstring>& defines) {
	// The staged shaders, the module's own host interfaces, and the module ABI's headers as the VSM stages them.
	return gpu.Pipeline(slab_gpu_test::CompileComputeShader(file,
		std::vector<std::wstring>{ GPU_TEST_INCLUDE_DIR, GPU_TEST_INCLUDE_DIR L"/StochasticShaders/fallback", MODULE_ABI_INCLUDE_DIR }, defines, nullptr, L"cs_6_6"));
}

int TestTraceArguments(Gpu& gpu) {
	const auto pipeline = Compile(gpu, STOTER_TRACE_ARGS_SHADER, { L"StochasticTraceArgsCS=CSMain" });
	uint32_t* const counter = gpu.Words(0, 2);
	uint32_t* const arguments = gpu.Words(1, 3);
	const auto run = [&](uint32_t rays) {
		Constants constants{};
		// Heap indices 0 and 1 are the counter and the arguments.
		constants[STOCHASTIC_ROOT_RAY_COUNTER] = 0;
		constants[STOCHASTIC_ROOT_RAY_ARGS] = 1;
		constants[STOCHASTIC_ROOT_RAY_CAPACITY] = rays;
		counter[0] = rays;
		counter[1] = 0;
		std::fill_n(arguments, 3, 0u);
		gpu.Dispatch(pipeline.Get(), constants, 1, 1);
	};
	run(1000);
	const uint64_t controlThreads = uint64_t{ arguments[0] } * arguments[1] * arguments[2] * STOCHASTIC_TRACE_GROUP_SIZE;
	if (counter[1] != 1000u || controlThreads < 1000u || controlThreads >= 1000u + STOCHASTIC_TRACE_GROUP_SIZE) {
		std::printf("CONTROL broken: 1000 rays gave count %u and %u x %u x %u groups\n", counter[1], arguments[0], arguments[1], arguments[2]);
		return 2;
	}
	std::puts("CONTROL ok");

	// 3840x2160 at half resolution, four samples a sampled pixel (Options::samplesPerPixel 2, doubled at downsample 2): the ray
	// list's capacity, reached when every sample needs a ray.
	constexpr uint32_t kRays = 1920u * 1080u * 4u;
	run(kRays);
	const uint64_t threads = uint64_t{ arguments[0] } * arguments[1] * arguments[2] * STOCHASTIC_TRACE_GROUP_SIZE;
	const bool fits = std::all_of(arguments, arguments + 3, [](uint32_t groups) { return groups <= D3D12_CS_DISPATCH_MAX_THREAD_GROUPS_PER_DIMENSION; });
	if (!fits || threads < kRays) {
		std::printf("BUG F2: expected at most 65535 groups a dimension covering %u rays, got %u x %u x %u\n", kRays, arguments[0], arguments[1], arguments[2]);
		return 1;
	}
	std::puts("PASS F2");
	return 0;
}

int TestTemporalSequence(Gpu& gpu) {
	const auto pipeline = Compile(gpu, STOTER_SEQUENCE_SHADER, {});
	constexpr uint32_t kPixels = 64u * 64u;
	uint32_t* const words = gpu.Words(0, kPixels);
	bool inRange = true;
	const auto distinct = [&](uint32_t frame) {
		Constants constants{};
		constants[1] = frame;
		std::fill_n(words, kPixels, 0u);
		gpu.Dispatch(pipeline.Get(), constants, 8, 8);
		for (uint32_t i = 0; i < kPixels; ++i) {
			float value;
			std::memcpy(&value, &words[i], sizeof(value));
			inRange = inRange && value >= 0.0f && value < 1.0f;
		}
		return std::set<uint32_t>(words, words + kPixels).size();
	};
	// Each pixel's offset is a 24-bit hash, so 4096 pixels have almost 4096 values, and adding one number to them all, modulo 1,
	// keeps them apart whatever the frame. 2048 leaves room for any reasonable precision (12 bits).
	constexpr size_t kExpected = 2048;
	const size_t early = distinct(10);
	if (early < kExpected || !inRange) {
		std::printf("CONTROL broken: %zu distinct values at frame 10\n", early);
		return 2;
	}
	std::puts("CONTROL ok");
	const size_t late = distinct(1000000);
	if (late < kExpected || !inRange) {
		std::printf("BUG F3: expected at least %zu distinct values over %u pixels at frame 1000000, got %zu (frame 10: %zu)\n", kExpected, kPixels, late, early);
		return 1;
	}
	std::puts("PASS F3");
	return 0;
}

} // namespace

int main(int argc, char** argv) {
	try {
		const std::string id = argc > 1 ? argv[1] : "";
		Require(id == "F2" || id == "F3", "usage: Regression_stoter_StochasticGpu F2|F3");
		Gpu gpu;
		return id == "F2" ? TestTraceArguments(gpu) : TestTemporalSequence(gpu);
	} catch (const std::exception& e) {
		std::printf("SETUP failed: %s\n", e.what());
		return 2;
	}
}
