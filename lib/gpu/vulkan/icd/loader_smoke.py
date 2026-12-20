#!/usr/bin/env python3
"""Optional macOS loader/ICD smoke test. Creates an instance, no device or dispatch."""
import argparse
import ctypes as c
import json
import os
from pathlib import Path
import sys

class ApplicationInfo(c.Structure):
    _fields_ = [("sType", c.c_uint32), ("pNext", c.c_void_p),
                ("pApplicationName", c.c_char_p), ("applicationVersion", c.c_uint32),
                ("pEngineName", c.c_char_p), ("engineVersion", c.c_uint32),
                ("apiVersion", c.c_uint32)]

class Extent3D(c.Structure):
    _fields_ = [("width", c.c_uint32), ("height", c.c_uint32), ("depth", c.c_uint32)]

class QueueFamily(c.Structure):
    _fields_ = [("flags", c.c_uint32), ("count", c.c_uint32),
                ("timestampBits", c.c_uint32), ("granularity", Extent3D)]

class Extension(c.Structure):
    _fields_ = [("name", c.c_char * 256), ("version", c.c_uint32)]

class QueueCreateInfo(c.Structure):
    _fields_ = [("sType", c.c_uint32), ("pNext", c.c_void_p), ("flags", c.c_uint32),
                ("family", c.c_uint32), ("count", c.c_uint32), ("priorities", c.POINTER(c.c_float))]

class DeviceCreateInfo(c.Structure):
    _fields_ = [("sType", c.c_uint32), ("pNext", c.c_void_p), ("flags", c.c_uint32),
                ("queueCount", c.c_uint32), ("queues", c.POINTER(QueueCreateInfo)),
                ("layerCount", c.c_uint32), ("layers", c.c_void_p),
                ("extensionCount", c.c_uint32), ("extensions", c.POINTER(c.c_char_p)),
                ("features", c.c_void_p)]

class InstanceCreateInfo(c.Structure):
    _fields_ = [("sType", c.c_uint32), ("pNext", c.c_void_p), ("flags", c.c_uint32),
                ("pApplicationInfo", c.POINTER(ApplicationInfo)),
                ("enabledLayerCount", c.c_uint32), ("ppEnabledLayerNames", c.c_void_p),
                ("enabledExtensionCount", c.c_uint32), ("ppEnabledExtensionNames", c.POINTER(c.c_char_p))]

class PropertiesPrefix(c.Structure):
    _fields_ = [("apiVersion", c.c_uint32), ("driverVersion", c.c_uint32),
                ("vendorID", c.c_uint32), ("deviceID", c.c_uint32),
                ("deviceType", c.c_uint32), ("deviceName", c.c_char * 256),
                ("pipelineCacheUUID", c.c_ubyte * 16)]

# The full properties structure includes limits and sparse properties. Reserve
# aligned storage larger than VkPhysicalDeviceProperties for the native write.
class PropertiesStorage(c.Union):
    _fields_ = [("alignment", c.c_uint64), ("bytes", c.c_ubyte * 4096),
                ("prefix", PropertiesPrefix)]

def enumerate_values(function, handle, element_type):
    for _ in range(4):
        count = c.c_uint32()
        result = function(handle, c.byref(count), None)
        if result not in (0, 5):
            raise RuntimeError(f"enumeration count failed: {result}")
        if count.value > 4096:
            raise RuntimeError("unreasonable enumeration count")
        if not count.value:
            return []
        values = (element_type * count.value)()
        result = function(handle, c.byref(count), values)
        if result == 0:
            return list(values[:count.value])
        if result != 5:
            raise RuntimeError(f"enumeration failed: {result}")
    raise RuntimeError("enumeration remained incomplete")

def bind(loader):
    loader.vkCreateInstance.argtypes = [c.POINTER(InstanceCreateInfo), c.c_void_p, c.POINTER(c.c_void_p)]
    loader.vkCreateInstance.restype = c.c_int32
    loader.vkDestroyInstance.argtypes = [c.c_void_p, c.c_void_p]
    loader.vkDestroyInstance.restype = None
    loader.vkEnumeratePhysicalDevices.argtypes = [c.c_void_p, c.POINTER(c.c_uint32), c.POINTER(c.c_void_p)]
    loader.vkEnumeratePhysicalDevices.restype = c.c_int32
    loader.vkGetPhysicalDeviceProperties.argtypes = [c.c_void_p, c.POINTER(PropertiesStorage)]
    loader.vkGetPhysicalDeviceProperties.restype = None
    loader.vkGetPhysicalDeviceQueueFamilyProperties.argtypes = [c.c_void_p, c.POINTER(c.c_uint32), c.POINTER(QueueFamily)]
    loader.vkGetPhysicalDeviceQueueFamilyProperties.restype = None
    loader.vkEnumerateDeviceExtensionProperties.argtypes = [c.c_void_p, c.c_char_p, c.POINTER(c.c_uint32), c.POINTER(Extension)]
    loader.vkEnumerateDeviceExtensionProperties.restype = c.c_int32
    loader.vkCreateDevice.argtypes = [c.c_void_p, c.POINTER(DeviceCreateInfo), c.c_void_p, c.POINTER(c.c_void_p)]
    loader.vkCreateDevice.restype = c.c_int32
    loader.vkDestroyDevice.argtypes = [c.c_void_p, c.c_void_p]
    loader.vkDestroyDevice.restype = None

class PipelineCacheInfo(c.Structure):
    _fields_ = [("sType", c.c_uint32), ("pNext", c.c_void_p), ("flags", c.c_uint32),
                ("initialDataSize", c.c_size_t), ("initialData", c.c_void_p)]

def probe_pipeline_cache(loader, device):
    loader.vkCreatePipelineCache.argtypes = [c.c_void_p, c.POINTER(PipelineCacheInfo), c.c_void_p, c.POINTER(c.c_uint64)]
    loader.vkCreatePipelineCache.restype = c.c_int32
    loader.vkGetPipelineCacheData.argtypes = [c.c_void_p, c.c_uint64, c.POINTER(c.c_size_t), c.c_void_p]
    loader.vkGetPipelineCacheData.restype = c.c_int32
    loader.vkDestroyPipelineCache.argtypes = [c.c_void_p, c.c_uint64, c.c_void_p]
    loader.vkDestroyPipelineCache.restype = None
    cache = c.c_uint64()
    info = PipelineCacheInfo(sType=17)
    code = loader.vkCreatePipelineCache(device, c.byref(info), None, c.byref(cache))
    if code != 0:
        return {"create_result": code}
    try:
        size = c.c_size_t()
        code = loader.vkGetPipelineCacheData(device, cache, c.byref(size), None)
        if code != 0 or size.value > 8 * 1024 * 1024:
            return {"query_result": code, "size": size.value}
        data = (c.c_ubyte * size.value)()
        code = loader.vkGetPipelineCacheData(device, cache, c.byref(size), data)
        if code != 0:
            return {"read_result": code, "size": size.value}
        seeded = c.c_uint64()
        info.initialDataSize = size.value
        info.initialData = c.cast(data, c.c_void_p)
        seed_code = loader.vkCreatePipelineCache(device, c.byref(info), None, c.byref(seeded))
        if seed_code == 0:
            loader.vkDestroyPipelineCache(device, seeded, None)
        return {"empty_bytes": size.value, "seed_create_result": seed_code,
                "compiled_pipelines": 0}
    finally:
        loader.vkDestroyPipelineCache(device, cache, None)

def describe_device(loader, physical, create_device, probe_cache=False):
    storage = PropertiesStorage()
    loader.vkGetPhysicalDeviceProperties(physical, c.byref(storage))
    props = storage.prefix
    count = c.c_uint32()
    loader.vkGetPhysicalDeviceQueueFamilyProperties(physical, c.byref(count), None)
    if count.value > 4096:
        raise RuntimeError("unreasonable queue family count")
    families = (QueueFamily * count.value)()
    loader.vkGetPhysicalDeviceQueueFamilyProperties(physical, c.byref(count), families)
    def extensions(handle, size, output):
        return loader.vkEnumerateDeviceExtensionProperties(handle, None, size, output)
    extensions = enumerate_values(extensions, physical, Extension)
    names = sorted(bytes(e.name).decode("ascii", "replace") for e in extensions)
    queues = [{"index": i, "flags": f.flags, "count": f.count, "timestamp_bits": f.timestampBits}
              for i, f in enumerate(families[:count.value])]
    result = {"name": bytes(props.deviceName).decode("utf-8", "replace"),
              "vendor_id": props.vendorID, "device_id": props.deviceID,
              "device_type": props.deviceType, "api_version": props.apiVersion,
              "driver_version": props.driverVersion, "pipeline_cache_uuid": bytes(props.pipelineCacheUUID).hex(),
              "queues": queues, "extensions": names, "device_create": "not_requested"}
    if create_device:
        family = next((q["index"] for q in queues if q["count"] and q["flags"] & 1), None)
        if family is None:
            result["device_create"] = "no_graphics_queue"
        else:
            portability = "VK_KHR_portability_subset" in names
            enabled = (c.c_char_p * 1)(b"VK_KHR_portability_subset") if portability else None
            priority = c.c_float(1)
            queue = QueueCreateInfo(sType=2, family=family, count=1, priorities=c.pointer(priority))
            info = DeviceCreateInfo(sType=3, queueCount=1, queues=c.pointer(queue),
                                    extensionCount=int(portability), extensions=enabled)
            device = c.c_void_p()
            code = loader.vkCreateDevice(physical, c.byref(info), None, c.byref(device))
            result["device_create"] = code
            if code == 0:
                try:
                    if probe_cache:
                        result["pipeline_cache_probe"] = probe_pipeline_cache(loader, device)
                finally:
                    loader.vkDestroyDevice(device, None)
    return result

def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--create-devices", action="store_true", help="create and destroy each graphics device without submitting work")
    parser.add_argument("--probe-pipeline-cache", action="store_true", help="create devices and round-trip an empty pipeline cache without GPU work")
    args = parser.parse_args()
    loader = c.CDLL(os.environ.get("ROSETTE_TEST_VULKAN_LOADER", "/usr/local/lib/libvulkan.1.dylib"))
    bind(loader)
    app = ApplicationInfo(sType=0, pApplicationName=b"Rosette ICD smoke", apiVersion=1 << 22)
    extensions = (c.c_char_p * 1)(b"VK_KHR_portability_enumeration")
    info = InstanceCreateInfo(sType=1, flags=1, pApplicationInfo=c.pointer(app),
                              enabledExtensionCount=1, ppEnabledExtensionNames=extensions)
    instance = c.c_void_p()
    result = loader.vkCreateInstance(c.byref(info), None, c.byref(instance))
    if result != 0:
        raise SystemExit(f"vkCreateInstance failed: {result}")
    try:
        devices = enumerate_values(loader.vkEnumeratePhysicalDevices, instance, c.c_void_p)
        if not devices:
            raise SystemExit("no physical devices enumerated")
        reports = [describe_device(loader, device, args.create_devices or args.probe_pipeline_cache, args.probe_pipeline_cache) for device in devices]
        print(json.dumps({"device_count": len(reports), "gpu_dispatch": False, "devices": reports}, indent=2))
        if (args.create_devices or args.probe_pipeline_cache) and any(r["device_create"] not in (0, "no_graphics_queue") for r in reports):
            raise SystemExit(1)
    finally:
        loader.vkDestroyInstance(instance, None)

if __name__ == "__main__":
    main()
