// port/sdk/d3d: the native Metal backend's shader modules and pipelines (metal_internal.h, T8b): the Xenos shader
// library provider (metal_shader_function: MSL source archive, prebuilt metallib, MSL source directory), the
// universal Xenos layout, render / compute pipeline states from s_gpu_graphics_state (cached by what Metal bakes into
// them), the argument buffer layout of every function (metal_bind.h) and an MTLBinaryArchive pipeline cache.
//
// Performance (S9): pipelines are built on first use (the frontend's prewarm is off on Metal); a render pipeline state
// is shared by every s_gpu_graphics_state that differs only in what an encoder sets (depth / stencil / cull / bias /
// stencil reference / blend constants), and new pipelines are added to a binary archive on a background queue so the
// next run finds their GPU code without compiling (<caches>/Halo3/metal3-xenos-pipelines-v3.bin; HALO3_METAL_BINARY_ARCHIVE=0
// turns it off).
#import <Metal/Metal.h>
#import <Foundation/Foundation.h>
#include "metal_bind.h"
#include "../../shaders/shader_pack.h"
#include "../../shaders/xenos_spirv_abi.h"
#include <dispatch/dispatch.h>
#include <new>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <atomic>
#include <unordered_map>
#include <vector>

#pragma clang diagnostic ignored "-Wunguarded-availability"
#pragma clang diagnostic ignored "-Wunguarded-availability-new"
#pragma clang diagnostic ignored "-Wdeprecated-declarations"

namespace {

// H3MS v1 (port/tools/metal/shaders.py, port/packaging/macos/launcher_macos.m): 64-byte header, 32-byte entries
// sorted by hash, zlib streams.
constexpr uint32_t k_msl_magic = 0x534D3348u, k_msl_version = 1, k_msl_header = 64, k_msl_entry = 32;

struct PsoKey {
    uint64_t vertex, fragment;          // module hashes (fragment 0: none)
    uint32_t variant, alpha_test;       // vertex variant mask (+ bit 31: point size), fragment specialization
    uint32_t topology_class;
    uint32_t color_formats[GPU_MAX_COLOR_ATTACHMENTS];
    uint32_t blend[GPU_MAX_COLOR_ATTACHMENTS][8];
    uint32_t depth_format, stencil_format;
    uint32_t alpha_to_coverage;
    uint32_t pad;
};
struct PsoKeyHash {
    size_t operator()(const PsoKey &k) const { return gpu_hash_bytes(2166136261u, &k, sizeof(k)); }
};
struct PsoKeyEqual {
    bool operator()(const PsoKey &a, const PsoKey &b) const { return memcmp(&a, &b, sizeof(a)) == 0; }
};

} // namespace

struct MetalPipelineState {
    os_unfair_lock lock = OS_UNFAIR_LOCK_INIT;
    MTLCompileOptions *options;
    // shader sources: the H3MS archive (mapped) and the source directories
    uint32_t sources_searched = 0;
    NSData *archive;
    const uint8_t *archive_entries = nullptr;
    uint32_t archive_count = 0;
    uint32_t archive_blob = 0;
    NSArray<NSString *> *source_dirs;
    // prebuilt libraries: HALO3_METAL_LIBRARY first (explicit), then the others after the source archive
    uint32_t libraries_searched = 0;
    id<MTLLibrary> explicit_library;
    NSSet<NSString *> *explicit_names;
    NSMutableArray<id<MTLLibrary>> *libraries;
    NSMutableArray<NSSet<NSString *> *> *library_names;
    std::unordered_map<uint64_t, id<MTLLibrary>> source_libraries; // hash -> library compiled from its source
    // modules
    std::unordered_map<uint64_t, MetalShaderModule *> modules;
    const s_shader_pack *pack = nullptr;          // the pack pack_modules indexes
    std::vector<MetalShaderModule *> pack_modules;
    MTLFunctionConstantValues *alpha_off, *alpha_on;
    // render pipeline states by what Metal bakes into them
    std::unordered_map<PsoKey, id<MTLRenderPipelineState>, PsoKeyHash, PsoKeyEqual> psos;
    // binary archive: `lookup` (read by pipeline creation), `record` (written on `queue`, serialized to `url`)
    id<MTLBinaryArchive> lookup, record;
    NSURL *archive_url;
    dispatch_queue_t queue;
    uint32_t recorded = 0, serialized = 0;     // additions so far / at the last serialization (queue only)
    // reports
    uint32_t prewarm_started = 0;
    std::atomic<uint32_t> prewarm_cancel{0};      // metal_pipeline_shutdown stops the prewarm
    dispatch_group_t prewarm_group = dispatch_group_create();
    uint32_t reported_v2 = 0, reported_stages = 0, reported_memory = 0;
};

namespace {

MetalPipelineState &pstate(MetalBackend &b)
{
    if (b.pipeline_state == nullptr) {
        MetalPipelineState *s = new MetalPipelineState{};
        s->options = [MTLCompileOptions new];
        s->options.languageVersion = MTLLanguageVersion3_0;
        s->options.preserveInvariance = YES; // [[position, invariant]]
        s->options.fastMathEnabled = NO;     // IEEE results, as the Vulkan SPIR-V (no fast-math reassociation)
        s->libraries = [NSMutableArray array];
        s->library_names = [NSMutableArray array];
        bool off = false, on = true;
        s->alpha_off = [MTLFunctionConstantValues new];
        [s->alpha_off setConstantValue:&off type:MTLDataTypeBool atIndex:0];
        s->alpha_on = [MTLFunctionConstantValues new];
        [s->alpha_on setConstantValue:&on type:MTLDataTypeBool atIndex:0];
        b.pipeline_state = s;
    }
    return *b.pipeline_state;
}

NSString *data_dir()
{
    if (const char *data = getenv("HALO3_DATA"))
        if (data[0] != '\0')
            return [NSString stringWithUTF8String:data];
    return [NSHomeDirectory() stringByAppendingPathComponent:@"Library/Application Support/Halo3"];
}

NSString *env_path(const char *name)
{
    const char *value = getenv(name);
    return value != nullptr && value[0] != '\0' ? [NSString stringWithUTF8String:value] : nil;
}

NSString *function_name(uint64_t hash)
{
    return [NSString stringWithFormat:@"h3_module_%016llx", (unsigned long long)hash];
}

uint32_t rd32(const uint8_t *p) { uint32_t v; memcpy(&v, p, 4); return v; }
uint64_t rd64(const uint8_t *p) { uint64_t v; memcpy(&v, p, 8); return v; }

// Maps the H3MS archive and lists the source directories (once). Caller holds the lock.
void find_sources(MetalBackend &b, MetalPipelineState &s)
{
    if (s.sources_searched)
        return;
    s.sources_searched = 1;
    NSString *data = data_dir();
    NSMutableArray<NSString *> *archives = [NSMutableArray array];
    if (NSString *env = env_path("HALO3_METAL_MSL_ARCHIVE"))
        [archives addObject:env];
    [archives addObject:[data stringByAppendingPathComponent:@"shaders/halo3_xenos.msl.pack"]];
    for (NSString *path in archives) {
        NSData *file = [NSData dataWithContentsOfFile:path options:NSDataReadingMappedIfSafe error:nil];
        if (file == nil)
            continue;
        const uint8_t *p = (const uint8_t *)file.bytes;
        const size_t size = file.length;
        if (size < k_msl_header || rd32(p) != k_msl_magic || rd32(p + 4) != k_msl_version ||
            rd32(p + 20) != k_msl_entry || rd32(p + 28) != XE_ABI_VERSION) {
            metal_log(b, "metal: %s is not an H3MS v1 ABI %u archive", path.UTF8String, XE_ABI_VERSION);
            continue;
        }
        const uint32_t count = rd32(p + 12), entries = rd32(p + 16), blob = rd32(p + 24);
        if ((uint64_t)entries + (uint64_t)count * k_msl_entry > blob || blob > size) {
            metal_log(b, "metal: %s has an invalid entry table", path.UTF8String);
            continue;
        }
        s.archive = file;
        s.archive_entries = p + entries;
        s.archive_count = count;
        s.archive_blob = blob;
        metal_log(b, "metal: Xenos MSL sources: %s (%u modules)", path.UTF8String, count);
        break;
    }
    NSMutableArray<NSString *> *dirs = [NSMutableArray array];
    if (NSString *env = env_path("HALO3_METAL_MSL_DIR"))
        [dirs addObject:env];
    [dirs addObject:[data stringByAppendingPathComponent:@"shaders/msl"]];
    [dirs addObject:[data stringByAppendingPathComponent:@"shaders/msl-cache/msl1"]];
    NSMutableArray<NSString *> *found = [NSMutableArray array];
    BOOL directory = NO;
    for (NSString *dir in dirs)
        if ([NSFileManager.defaultManager fileExistsAtPath:dir isDirectory:&directory] && directory)
            [found addObject:dir];
    s.source_dirs = found;
}

NSString *archive_source(MetalBackend &b, MetalPipelineState &s, uint64_t hash)
{
    if (s.archive_count == 0)
        return nil;
    uint32_t lo = 0, hi = s.archive_count;
    while (lo < hi) {
        const uint32_t mid = lo + (hi - lo) / 2;
        const uint64_t key = rd64(s.archive_entries + (size_t)mid * k_msl_entry);
        if (key < hash)
            lo = mid + 1;
        else
            hi = mid;
    }
    if (lo >= s.archive_count)
        return nil;
    const uint8_t *e = s.archive_entries + (size_t)lo * k_msl_entry;
    if (rd64(e) != hash)
        return nil;
    const uint32_t offset = rd32(e + 8), compressed = rd32(e + 12), size = rd32(e + 16);
    const size_t start = (size_t)s.archive_blob + offset;
    if (compressed < 6 || start + compressed > s.archive.length)
        return nil;
    // zlib (RFC 1950): a 2-byte header, raw DEFLATE (NSDataCompressionAlgorithmZlib), a 4-byte Adler-32
    NSData *deflated = [s.archive subdataWithRange:NSMakeRange(start + 2, compressed - 6)];
    NSError *error = nil;
    NSData *text = [deflated decompressedDataUsingAlgorithm:NSDataCompressionAlgorithmZlib error:&error];
    if (text == nil || text.length != size) {
        metal_log(b, "metal: the MSL source of %016llx could not be inflated", (unsigned long long)hash);
        return nil;
    }
    return [[NSString alloc] initWithData:text encoding:NSUTF8StringEncoding];
}

NSString *directory_source(MetalPipelineState &s, uint64_t hash)
{
    NSString *name = function_name(hash);
    for (NSString *dir in s.source_dirs) {
        NSString *a = [dir stringByAppendingPathComponent:[name stringByAppendingString:@".metal"]];
        NSString *text = [NSString stringWithContentsOfFile:a encoding:NSUTF8StringEncoding error:nil];
        if (text != nil)
            return text;
        NSString *bare = [dir stringByAppendingPathComponent:[NSString stringWithFormat:@"%016llx.metal",
                                                                                         (unsigned long long)hash]];
        text = [NSString stringWithContentsOfFile:bare encoding:NSUTF8StringEncoding error:nil];
        if (text != nil)
            return text;
    }
    return nil;
}

void add_library(MetalBackend &b, MetalPipelineState &s, NSString *path, bool is_explicit)
{
    if (path == nil || ![NSFileManager.defaultManager fileExistsAtPath:path])
        return;
    NSError *error = nil;
    id<MTLLibrary> library = [b.device newLibraryWithURL:[NSURL fileURLWithPath:path] error:&error];
    if (library == nil) {
        metal_log_error(b, path.UTF8String, error);
        return;
    }
    NSSet<NSString *> *names = [NSSet setWithArray:library.functionNames];
    metal_log(b, "metal: Xenos metallib: %s (%lu functions)", path.UTF8String, (unsigned long)names.count);
    if (is_explicit) {
        s.explicit_library = library;
        s.explicit_names = names;
    } else {
        [s.libraries addObject:library];
        [s.library_names addObject:names];
    }
}

// The prebuilt libraries (once). Caller holds the lock.
void find_libraries(MetalBackend &b, MetalPipelineState &s)
{
    if (s.libraries_searched)
        return;
    s.libraries_searched = 1;
    add_library(b, s, env_path("HALO3_METAL_LIBRARY"), true);
    add_library(b, s, [data_dir() stringByAppendingPathComponent:@"shaders/halo3_xenos.metallib"], false);
    NSString *resources = NSBundle.mainBundle.resourcePath;
    if (resources != nil)
        add_library(b, s, [resources stringByAppendingPathComponent:@"halo3.metallib"], false);
}

// The library holding h3_module_<hash>: HALO3_METAL_LIBRARY, the MSL source archive (compiled, cached), the prebuilt
// metallibs (data dir, bundle, metal_fallback_library), the MSL source directories (compiled, cached). Also returns
// the source when the function came from one. Thread-safe (compiles outside the lock).
id<MTLLibrary> library_for(MetalBackend &b, uint64_t hash, NSString **out_source)
{
    MetalPipelineState &s = pstate(b);
    NSString *name = function_name(hash);
    os_unfair_lock_lock(&s.lock);
    find_libraries(b, s);
    find_sources(b, s);
    auto cached = s.source_libraries.find(hash);
    id<MTLLibrary> library = cached != s.source_libraries.end() ? cached->second : nil;
    id<MTLLibrary> explicit_library = [s.explicit_names containsObject:name] ? s.explicit_library : nil;
    NSString *source = explicit_library == nil && library == nil ? archive_source(b, s, hash) : nil;
    id<MTLLibrary> prebuilt = nil;
    if (explicit_library == nil && library == nil && source == nil) {
        for (NSUInteger i = 0; i < s.libraries.count && prebuilt == nil; i++)
            if ([s.library_names[i] containsObject:name])
                prebuilt = s.libraries[i];
    }
    os_unfair_lock_unlock(&s.lock);
    if (explicit_library != nil)
        return explicit_library;
    if (library != nil) {
        if (out_source != nullptr)
            *out_source = metal_shader_source_for_hash(b, hash);
        return library;
    }
    if (prebuilt == nil && source == nil) {
        id<MTLLibrary> fallback = metal_fallback_library(b);
        if (fallback != nil && [fallback.functionNames containsObject:name])
            return fallback;
        os_unfair_lock_lock(&s.lock);
        source = directory_source(s, hash);
        os_unfair_lock_unlock(&s.lock);
    }
    if (prebuilt != nil)
        return prebuilt;
    if (source == nil)
        return nil;
    const uint64_t started = metal_now_ns();
    NSError *error = nil;
    library = [b.device newLibraryWithSource:source options:s.options error:&error];
    if (library == nil) {
        metal_log_error(b, name.UTF8String, error);
        return nil;
    }
    if (b.stats_log)
        metal_log(b, "metal: compiled %s from MSL in %.1f ms", name.UTF8String,
                  (double)(metal_now_ns() - started) * 1e-6);
    os_unfair_lock_lock(&s.lock);
    auto inserted = s.source_libraries.emplace(hash, library);
    library = inserted.first->second;
    os_unfair_lock_unlock(&s.lock);
    if (out_source != nullptr)
        *out_source = source;
    return library;
}

// ---- stage interfaces (MSL text) ----

// The body of `struct <name>` ({ .. }), empty when absent.
NSRange struct_body(NSString *source, NSString *name)
{
    NSRange head = [source rangeOfString:[NSString stringWithFormat:@"struct %@\n{", name]];
    if (head.location == NSNotFound)
        return NSMakeRange(NSNotFound, 0);
    const NSUInteger start = NSMaxRange(head);
    NSRange end = [source rangeOfString:@"\n};" options:0 range:NSMakeRange(start, source.length - start)];
    if (end.location == NSNotFound)
        return NSMakeRange(NSNotFound, 0);
    return NSMakeRange(start, end.location - start);
}

uint32_t user_locations(NSString *body)
{
    uint32_t mask = 0;
    const char *text = body.UTF8String;
    for (const char *p = strstr(text, "user(locn"); p != nullptr; p = strstr(p + 1, "user(locn")) {
        const unsigned n = (unsigned)strtoul(p + 9, nullptr, 10);
        if (n < 32)
            mask |= 1u << n;
    }
    return mask;
}

// Reads a module's interface from its source (once).
void module_interface(MetalBackend &b, MetalShaderModule &m, NSString *source)
{
    if (m.interface_known)
        return;
    if (source == nil)
        source = metal_shader_source_for_hash(b, m.hash);
    m.interface_known = 1;
    if (source == nil)
        return;
    NSString *name = function_name(m.hash);
    const bool vertex = m.type == MTLFunctionTypeVertex;
    NSRange body = struct_body(source, [name stringByAppendingString:vertex ? @"_out" : @"_in"]);
    if (body.location == NSNotFound) {
        m.locations = 0; // no struct: no user() interface
        return;
    }
    NSString *text = [source substringWithRange:body];
    m.locations = user_locations(text);
    if (vertex)
        m.writes_point_size = [text rangeOfString:@"[[point_size]]"].location != NSNotFound ? 1u : 0u;
}

// A vertex function that also writes (zero) the user(locnN) of `mask` and, with point_size, [[point_size]] 1.
id<MTLFunction> vertex_variant(MetalBackend &b, MetalShaderModule &m, uint32_t mask, uint32_t point_size)
{
    MetalPipelineState &s = pstate(b);
    os_unfair_lock_lock(&s.lock);
    for (const MetalShaderModule::Variant &v : m.variants)
        if (v.mask == mask && v.point_size == point_size) {
            id<MTLFunction> f = v.function;
            os_unfair_lock_unlock(&s.lock);
            return f;
        }
    os_unfair_lock_unlock(&s.lock);
    NSString *name = function_name(m.hash);
    NSString *source = metal_shader_source_for_hash(b, m.hash);
    id<MTLFunction> function = nil;
    if (source != nil) {
        NSRange body = struct_body(source, [name stringByAppendingString:@"_out"]);
        if (body.location != NSNotFound) {
            NSMutableString *extra = [NSMutableString string];
            for (uint32_t n = 0; n < 32; n++)
                if ((mask & (1u << n)) != 0)
                    [extra appendFormat:@"\n    float4 h3_pad_locn%u [[user(locn%u)]];", n, n];
            if (point_size)
                [extra appendString:@"\n    float h3_point_size [[point_size]];"];
            NSMutableString *patched = [source mutableCopy];
            [patched insertString:extra atIndex:NSMaxRange(body)];
            if (point_size)
                [patched replaceOccurrencesOfString:@"return out;" withString:@"out.h3_point_size = 1.0; return out;"
                                            options:0 range:NSMakeRange(0, patched.length)];
            NSError *error = nil;
            id<MTLLibrary> library = [b.device newLibraryWithSource:patched options:s.options error:&error];
            if (library == nil)
                metal_log_error(b, [name stringByAppendingString:@" (interface variant)"].UTF8String, error);
            function = [library newFunctionWithName:name];
        }
    }
    if (function == nil)
        metal_log(b, "metal: no interface variant of %s (outputs %08x, point size %u): its MSL source is needed",
                  name.UTF8String, mask, point_size);
    os_unfair_lock_lock(&s.lock);
    m.variants.push_back(MetalShaderModule::Variant{mask, point_size, function});
    os_unfair_lock_unlock(&s.lock);
    return function;
}

// ---- modules ----

MetalShaderModule *module_for_hash(MetalBackend &b, uint64_t hash)
{
    MetalPipelineState &s = pstate(b);
    os_unfair_lock_lock(&s.lock);
    auto found = s.modules.find(hash);
    MetalShaderModule *m = found != s.modules.end() ? found->second : nullptr;
    os_unfair_lock_unlock(&s.lock);
    if (m != nullptr)
        return m->function != nil ? m : nullptr;
    m = new MetalShaderModule{};
    m->hash = hash;
    NSString *source = nil;
    id<MTLLibrary> library = library_for(b, hash, &source);
    NSString *name = function_name(hash);
    if (library != nil) {
        NSError *error = nil;
        m->function = [library newFunctionWithName:name constantValues:s.alpha_off error:&error];
        if (m->function == nil)
            metal_log_error(b, name.UTF8String, error);
    } else {
        metal_log(b, "metal: no Metal function %s (no MSL source archive or metallib has it)", name.UTF8String);
    }
    if (m->function != nil) {
        m->type = m->function.functionType;
        if (source != nil)
            module_interface(b, *m, source);
    }
    os_unfair_lock_lock(&s.lock);
    auto inserted = s.modules.emplace(hash, m);
    if (!inserted.second) {
        delete m;
        m = inserted.first->second;
    }
    os_unfair_lock_unlock(&s.lock);
    return m->function != nil ? m : nullptr;
}

id<MTLFunction> module_function(MetalBackend &b, MetalShaderModule &m, uint32_t alpha_test)
{
    if (m.type != MTLFunctionTypeFragment || !alpha_test)
        return m.function;
    MetalPipelineState &s = pstate(b);
    os_unfair_lock_lock(&s.lock);
    id<MTLFunction> f = m.alpha_function;
    os_unfair_lock_unlock(&s.lock);
    if (f != nil)
        return f;
    id<MTLLibrary> library = library_for(b, m.hash, nullptr);
    NSError *error = nil;
    f = [library newFunctionWithName:function_name(m.hash) constantValues:s.alpha_on error:&error];
    if (f == nil) {
        metal_log_error(b, function_name(m.hash).UTF8String, error);
        return m.function;
    }
    os_unfair_lock_lock(&s.lock);
    if (m.alpha_function == nil)
        m.alpha_function = f;
    f = m.alpha_function;
    os_unfair_lock_unlock(&s.lock);
    return f;
}

MetalShaderModule *shader_module(gpu_shader shader) { return reinterpret_cast<MetalShaderModule *>(shader); }

// ---- argument layouts from reflection ----

void fill_layout(MetalArgLayout &out, id<MTLBinding> binding)
{
    if (binding.type != MTLBindingTypeBuffer)
        return;
    id<MTLBufferBinding> buffer = (id<MTLBufferBinding>)binding;
    MTLStructType *type = buffer.bufferStructType;
    out.entries.clear();
    out.bytes = 0;
    for (MTLStructMember *member in type.members) {
        const uint32_t offset = (uint32_t)member.offset;
        out.entries.push_back((uint32_t)member.argumentIndex | offset << 16);
        if (offset + 8 > out.bytes)
            out.bytes = offset + 8;
    }
    out.count = (uint32_t)out.entries.size();
}

void fill_layouts(MetalShaderModule &m, NSArray<id<MTLBinding>> *bindings)
{
    for (id<MTLBinding> binding in bindings)
        if (binding.type == MTLBindingTypeBuffer && binding.index < 2)
            fill_layout(m.layouts[binding.index], binding);
    m.layouts_known = 1;
}

const MetalArgLayout *layout_of(const MetalShaderModule *m, uint32_t set)
{
    return m != nullptr && m->layouts[set].count != 0 ? &m->layouts[set] : nullptr;
}

// ---- binary archive ----

NSURL *caches_url()
{
    NSURL *caches = [NSFileManager.defaultManager URLsForDirectory:NSCachesDirectory inDomains:NSUserDomainMask].firstObject;
    return [caches URLByAppendingPathComponent:@"Halo3" isDirectory:YES];
}

void archive_open(MetalBackend &b, MetalPipelineState &s)
{
    if (s.queue != nullptr || b.compile_only)
        return;
    const char *setting = getenv("HALO3_METAL_BINARY_ARCHIVE");
    if (setting != nullptr && strcmp(setting, "0") == 0)
        return;
    NSURL *dir = caches_url();
    if (![NSFileManager.defaultManager createDirectoryAtURL:dir withIntermediateDirectories:YES attributes:nil error:nil])
        return;
    s.archive_url = [dir URLByAppendingPathComponent:@"metal3-xenos-pipelines-v3.bin"];
    const bool exists = [NSFileManager.defaultManager fileExistsAtPath:s.archive_url.path];
    auto open = [&](bool from_file) -> id<MTLBinaryArchive> {
        MTLBinaryArchiveDescriptor *d = [MTLBinaryArchiveDescriptor new];
        if (from_file)
            d.url = s.archive_url;
        return [b.device newBinaryArchiveWithDescriptor:d error:nil];
    };
    s.lookup = exists ? open(true) : nil;
    s.record = exists ? open(true) : nil;
    if (s.record == nil) {
        s.lookup = nil;
        s.record = open(false);
    }
    if (s.record == nil)
        return;
    s.queue = dispatch_queue_create("halo3.metal.pipeline-archive", DISPATCH_QUEUE_SERIAL);
    metal_log(b, "metal: pipeline archive %s (%s)", s.archive_url.path.UTF8String,
              s.lookup != nil ? "loaded" : "new");
}

// queue only
void archive_serialize(MetalBackend &b, MetalPipelineState &s)
{
    if (s.record == nil || s.recorded == s.serialized)
        return;
    NSURL *tmp = [s.archive_url URLByAppendingPathExtension:@"tmp"];
    NSError *error = nil;
    if ([s.record serializeToURL:tmp error:&error]) {
        if (rename(tmp.fileSystemRepresentation, s.archive_url.fileSystemRepresentation) == 0)
            s.serialized = s.recorded;
        else
            [NSFileManager.defaultManager removeItemAtURL:tmp error:nil];
    } else {
        metal_log_error(b, "serializing the pipeline archive (no more pipelines are added this run)", error);
        s.record = nil;
    }
}

void archive_add_render(MetalBackend &b, MTLRenderPipelineDescriptor *descriptor)
{
    MetalPipelineState &s = pstate(b);
    if (s.queue == nullptr)
        return;
    MTLRenderPipelineDescriptor *copy = [descriptor copy];
    copy.binaryArchives = nil;
    MetalBackend *backend = &b;
    dispatch_async(s.queue, ^{
        MetalPipelineState &q = *backend->pipeline_state;
        if (q.record != nil && [q.record addRenderPipelineFunctionsWithDescriptor:copy error:nil] && ++q.recorded - q.serialized >= 16)
            archive_serialize(*backend, q);
    });
}

void archive_add_compute(MetalBackend &b, MTLComputePipelineDescriptor *descriptor)
{
    MetalPipelineState &s = pstate(b);
    if (s.queue == nullptr)
        return;
    MTLComputePipelineDescriptor *copy = [descriptor copy];
    copy.binaryArchives = nil;
    MetalBackend *backend = &b;
    dispatch_async(s.queue, ^{
        MetalPipelineState &q = *backend->pipeline_state;
        if (q.record != nil && [q.record addComputePipelineFunctionsWithDescriptor:copy error:nil] && ++q.recorded - q.serialized >= 16)
            archive_serialize(*backend, q);
    });
}

// ---- state translation ----

const MTLBlendFactor k_blend_factor[15] = {
    MTLBlendFactorZero, MTLBlendFactorOne, MTLBlendFactorSourceColor, MTLBlendFactorOneMinusSourceColor,
    MTLBlendFactorDestinationColor, MTLBlendFactorOneMinusDestinationColor, MTLBlendFactorSourceAlpha,
    MTLBlendFactorOneMinusSourceAlpha, MTLBlendFactorDestinationAlpha, MTLBlendFactorOneMinusDestinationAlpha,
    MTLBlendFactorBlendColor, MTLBlendFactorOneMinusBlendColor, MTLBlendFactorBlendAlpha,
    MTLBlendFactorOneMinusBlendAlpha, MTLBlendFactorSourceAlphaSaturated,
};
const MTLBlendOperation k_blend_op[5] = {
    MTLBlendOperationAdd, MTLBlendOperationSubtract, MTLBlendOperationReverseSubtract, MTLBlendOperationMin,
    MTLBlendOperationMax,
};

MTLBlendFactor blend_factor(uint32_t f, MTLBlendFactor fallback) { return f < 15 ? k_blend_factor[f] : fallback; }
MTLBlendOperation blend_op(uint32_t op) { return op < 5 ? k_blend_op[op] : MTLBlendOperationAdd; }

MTLColorWriteMask write_mask(uint32_t mask)
{
    return (MTLColorWriteMask)(((mask & GPU_COLOR_WRITE_R) ? MTLColorWriteMaskRed : 0) |
                               ((mask & GPU_COLOR_WRITE_G) ? MTLColorWriteMaskGreen : 0) |
                               ((mask & GPU_COLOR_WRITE_B) ? MTLColorWriteMaskBlue : 0) |
                               ((mask & GPU_COLOR_WRITE_A) ? MTLColorWriteMaskAlpha : 0));
}

MTLPrimitiveType primitive_type(uint32_t topology)
{
    switch (topology) {
    case k_gpu_topology_point_list: return MTLPrimitiveTypePoint;
    case k_gpu_topology_line_list: return MTLPrimitiveTypeLine;
    case k_gpu_topology_line_strip: return MTLPrimitiveTypeLineStrip;
    case k_gpu_topology_triangle_strip: return MTLPrimitiveTypeTriangleStrip;
    default: return MTLPrimitiveTypeTriangle; // lists (fans arrive as lists: caps.triangle_fans 0)
    }
}

MTLPrimitiveTopologyClass topology_class(uint32_t topology)
{
    switch (topology) {
    case k_gpu_topology_point_list: return MTLPrimitiveTopologyClassPoint;
    case k_gpu_topology_line_list:
    case k_gpu_topology_line_strip: return MTLPrimitiveTopologyClassLine;
    default: return MTLPrimitiveTopologyClassTriangle;
    }
}

bool has_depth(uint32_t format) { return (metal_format_info(format).flags & k_metal_format_depth) != 0; }
bool has_stencil(uint32_t format) { return (metal_format_info(format).flags & k_metal_format_stencil) != 0; }

// The PSO key of a graphics state (what MTLRenderPipelineDescriptor holds).
void pso_key(MetalBackend &b, const s_gpu_graphics_state &state, PsoKey &key)
{
    const uint32_t colors = state.color_attachment_count < GPU_MAX_COLOR_ATTACHMENTS ? state.color_attachment_count
                                                                                     : GPU_MAX_COLOR_ATTACHMENTS;
    for (uint32_t i = 0; i < colors; i++) {
        const uint32_t format = state.color_formats[i];
        if (format == k_gpu_format_undefined || metal_format(format) == MTLPixelFormatInvalid)
            continue;
        key.color_formats[i] = (uint32_t)metal_format(format);
        const s_gpu_blend_attachment &a = state.blend[i];
        key.blend[i][7] = a.write_mask & GPU_COLOR_WRITE_ALL;
        // integer formats never blend; others only when the backend says they can
        const bool blendable = (metal_format_info(format).flags & k_metal_format_integer) == 0 &&
                               b.base.ops->format_blendable_filterable(&b.base, format) != 0;
        if (a.enable && blendable) {
            key.blend[i][0] = 1;
            key.blend[i][1] = a.src_color;
            key.blend[i][2] = a.dst_color;
            key.blend[i][3] = a.color_op;
            key.blend[i][4] = a.src_alpha;
            key.blend[i][5] = a.dst_alpha;
            key.blend[i][6] = a.alpha_op;
        }
    }
    if (state.depth_format != k_gpu_format_undefined && has_depth(state.depth_format)) {
        key.depth_format = (uint32_t)metal_format(state.depth_format);
        if (has_stencil(state.depth_format))
            key.stencil_format = key.depth_format;
    }
    if (state.stencil_format != k_gpu_format_undefined && has_stencil(state.stencil_format))
        key.stencil_format = (uint32_t)metal_format(state.stencil_format);
    key.alpha_to_coverage = state.alpha_to_coverage ? 1u : 0u;
    key.topology_class = (uint32_t)topology_class(state.topology);
}

MTLRenderPipelineDescriptor *pso_descriptor(const PsoKey &key, id<MTLFunction> vertex, id<MTLFunction> fragment)
{
    MTLRenderPipelineDescriptor *d = [MTLRenderPipelineDescriptor new];
    d.vertexFunction = vertex;
    d.fragmentFunction = fragment;
    for (uint32_t i = 0; i < GPU_MAX_COLOR_ATTACHMENTS; i++) {
        if (key.color_formats[i] == 0)
            continue;
        MTLRenderPipelineColorAttachmentDescriptor *c = d.colorAttachments[i];
        c.pixelFormat = (MTLPixelFormat)key.color_formats[i];
        c.writeMask = fragment != nil ? write_mask(key.blend[i][7]) : MTLColorWriteMaskNone;
        if (key.blend[i][0]) {
            c.blendingEnabled = YES;
            c.sourceRGBBlendFactor = blend_factor(key.blend[i][1], MTLBlendFactorOne);
            c.destinationRGBBlendFactor = blend_factor(key.blend[i][2], MTLBlendFactorZero);
            c.rgbBlendOperation = blend_op(key.blend[i][3]);
            c.sourceAlphaBlendFactor = blend_factor(key.blend[i][4], MTLBlendFactorOne);
            c.destinationAlphaBlendFactor = blend_factor(key.blend[i][5], MTLBlendFactorZero);
            c.alphaBlendOperation = blend_op(key.blend[i][6]);
        }
    }
    d.depthAttachmentPixelFormat = (MTLPixelFormat)key.depth_format;
    d.stencilAttachmentPixelFormat = (MTLPixelFormat)key.stencil_format;
    d.rasterSampleCount = 1; // Metal images are single-sampled (metal_resources.mm)
    d.alphaToCoverageEnabled = key.alpha_to_coverage != 0;
    d.inputPrimitiveTopology = (MTLPrimitiveTopologyClass)key.topology_class;
    return d;
}

// The user(locnN) a "Fragment input(s) `user(locn5),user(locn6)` mismatching vertex shader output ..." error names.
uint32_t mismatched_locations(NSError *error)
{
    if (error == nil)
        return 0;
    NSString *text = error.localizedDescription;
    if ([text rangeOfString:@"Fragment input"].location == NSNotFound)
        return 0;
    return user_locations(text);
}

} // namespace

// ---- the library provider (metal_internal.h) ----

NSString *metal_shader_source_for_hash(MetalBackend &b, uint64_t hash)
{
    MetalPipelineState &s = pstate(b);
    os_unfair_lock_lock(&s.lock);
    find_sources(b, s);
    NSString *source = archive_source(b, s, hash);
    if (source == nil)
        source = directory_source(s, hash);
    os_unfair_lock_unlock(&s.lock);
    return source;
}

id<MTLFunction> metal_shader_function(MetalBackend &b, uint64_t hash, MTLFunctionConstantValues *constants)
{
    NSString *name = function_name(hash);
    if (constants == nil) {
        os_unfair_lock_lock(&b.functions_lock);
        id<MTLFunction> cached = b.functions[@(hash)];
        os_unfair_lock_unlock(&b.functions_lock);
        if (cached != nil)
            return cached;
    }
    id<MTLLibrary> library = library_for(b, hash, nullptr);
    if (library == nil)
        return nil;
    if (constants != nil)
        return [library newFunctionWithName:name constantValues:constants error:nil];
    id<MTLFunction> function = [library newFunctionWithName:name constantValues:pstate(b).alpha_off error:nil];
    if (function == nil)
        return nil;
    os_unfair_lock_lock(&b.functions_lock);
    if (id<MTLFunction> raced = b.functions[@(hash)])
        function = raced;
    else
        b.functions[@(hash)] = function;
    os_unfair_lock_unlock(&b.functions_lock);
    return function;
}

// Compiles every module of the MSL source archive into its cached library on a concurrent background queue (a cold
// runtime compile of every module is ~50 s; the libraries are cached by the system's Metal compiler cache afterwards
// too). Returns the number of modules queued (0: no archive or already started). Any thread.
uint32_t metal_prewarm_all_modules(MetalBackend &b)
{
    MetalPipelineState &s = pstate(b);
    os_unfair_lock_lock(&s.lock);
    find_sources(b, s);
    const uint32_t count = s.prewarm_started ? 0u : s.archive_count;
    s.prewarm_started = 1;
    std::vector<uint64_t> hashes;
    for (uint32_t i = 0; i < count; i++)
        hashes.push_back(rd64(s.archive_entries + (size_t)i * k_msl_entry));
    os_unfair_lock_unlock(&s.lock);
    if (count == 0)
        return 0;
    MetalBackend *backend = &b;
    dispatch_queue_t queue = dispatch_get_global_queue(QOS_CLASS_UTILITY, 0);
    const uint64_t started = metal_now_ns();
    std::atomic<uint32_t> *left = new std::atomic<uint32_t>(count);
    std::atomic<uint32_t> *cancel = &s.prewarm_cancel;
    dispatch_group_t group = s.prewarm_group;
    // a few at a time: the compiler service is itself parallel and the game keeps running
    dispatch_semaphore_t slots = dispatch_semaphore_create(3);
    dispatch_group_async(group, queue, ^{
        for (uint64_t hash : hashes) {
            dispatch_semaphore_wait(slots, DISPATCH_TIME_FOREVER);
            if (cancel->load()) {
                dispatch_semaphore_signal(slots);
                break;
            }
            dispatch_group_async(group, queue, ^{
                @autoreleasepool {
                    if (!cancel->load())
                        library_for(*backend, hash, nullptr);
                }
                dispatch_semaphore_signal(slots);
                if (left->fetch_sub(1) == 1 && !cancel->load())
                    metal_log(*backend, "metal: prewarmed %u Xenos modules in %.1f s", count,
                              (double)(metal_now_ns() - started) * 1e-9);
            });
        }
    });
    metal_log(b, "metal: prewarming %u Xenos modules in the background", count);
    return count;
}

void metal_pipeline_dynamic_state(MetalBackend &b, const s_gpu_graphics_state &state, MetalPipeline &out)
{
    // depth / stencil tests only with the attachments the state names (an encoder without depth ignores them, but the
    // state's attachment formats are what the pass has)
    s_gpu_graphics_state ds = state;
    if (state.depth_format == k_gpu_format_undefined || !has_depth(state.depth_format))
        ds.depth_test = ds.depth_write = 0;
    const bool stencil = (state.depth_format != k_gpu_format_undefined && has_stencil(state.depth_format)) ||
                         (state.stencil_format != k_gpu_format_undefined && has_stencil(state.stencil_format));
    if (!stencil)
        ds.stencil_test = 0;
    out.depth_stencil = metal_depth_stencil_state(b, ds);
    out.primitive = primitive_type(state.topology);
    out.point_list = state.topology == k_gpu_topology_point_list ? 1u : 0u;
    out.cull = state.cull_mode == k_gpu_cull_front ? MTLCullModeFront
               : state.cull_mode == k_gpu_cull_back ? MTLCullModeBack : MTLCullModeNone;
    // D3D's orientation (gpu_backend.h e_gpu_front_face): Metal's viewport already has D3D's y-down framebuffer and
    // y-up NDC (Vulkan's negative-height viewport), so the D3D winding holds as it is
    out.winding = state.front_face == k_gpu_front_face_counter_clockwise ? MTLWindingCounterClockwise
                                                                         : MTLWindingClockwise;
    out.fill = state.polygon_mode == k_gpu_polygon_line ? MTLTriangleFillModeLines : MTLTriangleFillModeFill;
    out.depth_bias = state.depth_bias_enable ? state.depth_bias_constant : 0.0f;
    out.depth_slope = state.depth_bias_enable ? state.depth_bias_slope : 0.0f;
    out.stencil_front = ds.stencil_test ? state.stencil_front.reference & 0xffu : 0u;
    out.stencil_back = ds.stencil_test ? state.stencil_back.reference & 0xffu : 0u;
    memcpy(out.blend_constants, state.blend_constants, sizeof(out.blend_constants));
}

namespace {

// ---- the ops ----

void report_once(MetalBackend &b, uint32_t &flag, const char *text)
{
    if (flag++ == 0)
        metal_log(b, "%s", text);
}

// Version 2 (Performance) packs: Metal takes ABI 5 Xenos packs only (caps.shader_module_format, the frontend's pack
// check); these never run on Metal.
gpu_shader op_pack_shader_module(s_gpu_backend *gpu, s_shader_pack *, uint32_t, const char **out_entry)
{
    if (out_entry != nullptr)
        *out_entry = nullptr;
    report_once(metal(gpu), pstate(metal(gpu)).reported_v2, "metal: version 2 shader packs are not supported");
    return GPU_NULL_HANDLE;
}

s_gpu_pipeline *op_pack_graphics_pipeline(s_gpu_backend *gpu, s_shader_pack *, uint32_t, uint32_t,
                                          const s_xenos_vertex_declaration *, const s_gpu_graphics_state *)
{
    report_once(metal(gpu), pstate(metal(gpu)).reported_v2, "metal: version 2 shader packs are not supported");
    return nullptr;
}

s_gpu_pipeline *op_pack_compute_pipeline(s_gpu_backend *gpu, s_shader_pack *, uint32_t)
{
    report_once(metal(gpu), pstate(metal(gpu)).reported_v2, "metal: version 2 shader packs are not supported");
    return nullptr;
}

// A Xenos module: its MetalShaderModule (the function specialized with alpha_test_enable false; layouts and the
// alpha-tested specialization come later). Cached by module index for the pack, by hash for the backend's life.
gpu_shader op_pack_xenos_module(s_gpu_backend *gpu, s_shader_pack *pack, uint32_t index)
{
    MetalBackend &b = metal(gpu);
    if (shader_pack_version(pack) != SHADER_PACK_VERSION_XENOS || index >= shader_pack_module_count(pack))
        return GPU_NULL_HANDLE;
    MetalPipelineState &s = pstate(b);
    os_unfair_lock_lock(&s.lock);
    if (s.pack != pack) {
        s.pack = pack;
        s.pack_modules.assign(shader_pack_module_count(pack), nullptr);
    }
    MetalShaderModule *m = s.pack_modules[index];
    os_unfair_lock_unlock(&s.lock);
    if (m != nullptr)
        return m->function != nil ? (gpu_shader)(void *)m : GPU_NULL_HANDLE;
    const uint64_t hash = shader_pack_module_hash(pack, index);
    m = module_for_hash(b, hash);
    if (m == nullptr) {
        os_unfair_lock_lock(&s.lock);
        auto found = s.modules.find(hash);
        m = found != s.modules.end() ? found->second : nullptr;
        os_unfair_lock_unlock(&s.lock);
    }
    os_unfair_lock_lock(&s.lock);
    if (s.pack == pack && index < s.pack_modules.size())
        s.pack_modules[index] = m;
    os_unfair_lock_unlock(&s.lock);
    return m != nullptr && m->function != nil ? (gpu_shader)(void *)m : GPU_NULL_HANDLE;
}

void op_pack_release(s_gpu_backend *gpu)
{
    MetalPipelineState &s = pstate(metal(gpu));
    os_unfair_lock_lock(&s.lock);
    s.pack = nullptr;
    s.pack_modules.clear();
    os_unfair_lock_unlock(&s.lock);
}

int op_xenos_layout(s_gpu_backend *gpu, s_shader_pack *pack, s_gpu_xenos_layout *out)
{
    MetalBackend &b = metal(gpu);
    if (shader_pack_version(pack) != SHADER_PACK_VERSION_XENOS) {
        metal_log(b, "metal: the Xenos layout needs a version 3 (SPIR-V) Xenos pack");
        return 0;
    }
    if (shader_pack_xenos_abi_version(pack) != XE_ABI_VERSION) {
        metal_log(b, "metal: Xenos ABI %u packs are not supported (Metal runs ABI %u: shaderpack --xenos-abi 5)",
                  shader_pack_xenos_abi_version(pack), XE_ABI_VERSION);
        return 0;
    }
    MetalPipelineState &s = pstate(b);
    os_unfair_lock_lock(&s.lock);
    find_libraries(b, s);
    find_sources(b, s);
    const bool any = s.explicit_library != nil || s.archive_count != 0 || s.libraries.count != 0 ||
                     s.source_dirs.count != 0;
    os_unfair_lock_unlock(&s.lock);
    if (!any && metal_fallback_library(b) == nil)
        metal_log(b, "metal: no Xenos shader library: set HALO3_METAL_MSL_ARCHIVE (an H3MS archive) or "
                     "HALO3_METAL_LIBRARY (a metallib); every draw will be skipped");
    archive_open(b, s);
    const char *prewarm = getenv("HALO3_METAL_PREWARM");
    if (prewarm != nullptr && strcmp(prewarm, "0") != 0)
        metal_prewarm_all_modules(b);
    out->layout = (gpu_pipeline_layout)k_metal_pipeline_layout_xenos;
    out->constants = (gpu_bind_layout)k_metal_bind_layout_constants;
    out->textures = (gpu_bind_layout)k_metal_bind_layout_textures;
    return 1;
}

// The render pipeline state of (vertex, fragment, alpha test, the state's PSO fields), from the cache or made (with a
// vertex variant when the fragment function reads more than the vertex function writes). Fills the modules' layouts
// from reflection the first time.
id<MTLRenderPipelineState> render_pso(MetalBackend &b, MetalShaderModule *vs, MetalShaderModule *ps,
                                      const s_gpu_graphics_state &state, uint32_t alpha_test)
{
    MetalPipelineState &s = pstate(b);
    PsoKey key = {};
    key.vertex = vs->hash;
    key.fragment = ps != nullptr ? ps->hash : 0;
    key.alpha_test = ps != nullptr && alpha_test ? 1u : 0u;
    pso_key(b, state, key);
    // the stage interface: what the fragment function reads that the vertex function does not write
    if (ps != nullptr) {
        module_interface(b, *vs, nil);
        module_interface(b, *ps, nil);
        if (vs->locations != ~0u && ps->locations != ~0u)
            key.variant = ps->locations & ~vs->locations;
    }
    const bool point_size = state.topology == k_gpu_topology_point_list && vs->interface_known &&
                            vs->locations != ~0u && !vs->writes_point_size;
    if (point_size)
        key.variant |= 1u << 31;
    os_unfair_lock_lock(&s.lock);
    auto found = s.psos.find(key);
    id<MTLRenderPipelineState> pso = found != s.psos.end() ? found->second : nil;
    os_unfair_lock_unlock(&s.lock);
    if (pso != nil)
        return pso;

    const uint64_t started = metal_now_ns();
    id<MTLFunction> fragment = ps != nullptr ? module_function(b, *ps, key.alpha_test) : nil;
    uint32_t variant = key.variant;
    for (uint32_t attempt = 0; attempt < 2; attempt++) {
        id<MTLFunction> vertex = variant != 0 ? vertex_variant(b, *vs, variant & 0x7fffffffu, variant >> 31)
                                              : vs->function;
        if (vertex == nil)
            return nil;
        MTLRenderPipelineDescriptor *d = pso_descriptor(key, vertex, fragment);
        if (s.lookup != nil)
            d.binaryArchives = @[s.lookup];
        const bool reflect = !vs->layouts_known || (ps != nullptr && !ps->layouts_known);
        NSError *error = nil;
        MTLAutoreleasedRenderPipelineReflection reflection = nil;
        pso = reflect ? [b.device newRenderPipelineStateWithDescriptor:d
                                                               options:MTLPipelineOptionBindingInfo |
                                                                       MTLPipelineOptionBufferTypeInfo
                                                            reflection:&reflection error:&error]
                      : [b.device newRenderPipelineStateWithDescriptor:d error:&error];
        if (pso != nil) {
            if (reflect) {
                os_unfair_lock_lock(&s.lock);
                if (!vs->layouts_known)
                    fill_layouts(*vs, reflection.vertexBindings);
                if (ps != nullptr && !ps->layouts_known)
                    fill_layouts(*ps, reflection.fragmentBindings);
                os_unfair_lock_unlock(&s.lock);
            }
            // pipelines without a fragment stage that writes color (depth only, or every write mask off) make
            // the archive fail to serialize ("expecting 'fragment' stage"): they are left out
            bool writes_color = false;
            for (uint32_t i = 0; i < GPU_MAX_COLOR_ATTACHMENTS; i++)
                writes_color = writes_color || (key.color_formats[i] != 0 && key.blend[i][7] != 0);
            if (fragment != nil && writes_color)
                archive_add_render(b, d);
            break;
        }
        const uint32_t missing = mismatched_locations(error);
        if (attempt == 0 && missing != 0 && (missing & ~(variant & 0x7fffffffu)) != 0) {
            variant |= missing; // the fragment function's source was not at hand: the error names what is missing
            continue;
        }
        metal_log(b, "metal: render pipeline %016llx / %016llx: %s", (unsigned long long)key.vertex,
                  (unsigned long long)key.fragment,
                  error != nil ? error.localizedDescription.UTF8String : "unknown error");
        return nil;
    }
    b.pipelines_created.fetch_add(1);
    const double ms = (double)(metal_now_ns() - started) * 1e-6;
    if (b.stats_log && ms > 30.0)
        metal_log(b, "metal: render pipeline %016llx / %016llx built in %.1f ms", (unsigned long long)key.vertex,
                  (unsigned long long)key.fragment, ms);
    os_unfair_lock_lock(&s.lock);
    auto inserted = s.psos.emplace(key, pso);
    pso = inserted.first->second;
    os_unfair_lock_unlock(&s.lock);
    return pso;
}

s_gpu_pipeline *op_graphics_pipeline_create_stages(s_gpu_backend *gpu, const s_gpu_shader_stage *stages,
                                                   uint32_t stage_count, gpu_pipeline_layout layout,
                                                   const s_gpu_graphics_state *state, uint32_t)
{
    MetalBackend &b = metal(gpu);
    MetalShaderModule *vs = nullptr, *ps = nullptr;
    for (uint32_t i = 0; i < stage_count; i++) {
        switch (stages[i].stage) {
        case k_gpu_stage_vertex: vs = shader_module(stages[i].module); break;
        case k_gpu_stage_fragment: ps = shader_module(stages[i].module); break;
        default:
            // caps.geometry / caps.tessellation are 0: the frontend does not ask for these
            report_once(b, pstate(b).reported_stages,
                        "metal: geometry / tessellation stages are not supported (pipeline skipped)");
            return nullptr;
        }
    }
    if (vs == nullptr || vs->function == nil || (ps != nullptr && ps->function == nil) ||
        layout != (gpu_pipeline_layout)k_metal_pipeline_layout_xenos)
        return nullptr;
    // xe_state: fragcoord_offset[0] carries alpha_test_enable (specialization constant 0) for Xenos pipelines
    const uint32_t alpha_test = state->fragcoord_offset[0] != 0 ? 1u : 0u;
    id<MTLRenderPipelineState> pso = render_pso(b, vs, ps, *state, alpha_test);
    if (pso == nil)
        return nullptr;
    MetalPipeline *p = new (std::nothrow) MetalPipeline{};
    if (p == nullptr)
        return nullptr;
    p->bind_point = k_gpu_bind_graphics;
    p->render = pso;
    metal_pipeline_dynamic_state(b, *state, *p);
    p->layouts[0][0] = layout_of(vs, 0);
    p->layouts[0][1] = layout_of(vs, 1);
    p->layouts[1][0] = layout_of(ps, 0);
    p->layouts[1][1] = layout_of(ps, 1);
    p->hashes[0] = vs->hash;
    p->hashes[1] = ps != nullptr ? ps->hash : 0;
    return reinterpret_cast<s_gpu_pipeline *>(p);
}

gpu_pipeline_handle op_compute_pipeline_create_handle(s_gpu_backend *gpu, gpu_shader module, const char *,
                                                      gpu_pipeline_layout)
{
    MetalBackend &b = metal(gpu);
    MetalShaderModule *cs = shader_module(module);
    if (cs == nullptr || cs->function == nil || cs->type != MTLFunctionTypeKernel)
        return GPU_NULL_HANDLE;
    MetalPipelineState &s = pstate(b);
    MTLComputePipelineDescriptor *d = [MTLComputePipelineDescriptor new];
    d.computeFunction = cs->function;
    if (s.lookup != nil)
        d.binaryArchives = @[s.lookup];
    const bool reflect = !cs->layouts_known;
    NSError *error = nil;
    MTLAutoreleasedComputePipelineReflection reflection = nil;
    id<MTLComputePipelineState> state =
        [b.device newComputePipelineStateWithDescriptor:d
                                                options:reflect ? MTLPipelineOptionBindingInfo |
                                                                      MTLPipelineOptionBufferTypeInfo
                                                                : MTLPipelineOptionNone
                                             reflection:reflect ? &reflection : nullptr error:&error];
    if (state == nil) {
        metal_log(b, "metal: compute pipeline %016llx: %s", (unsigned long long)cs->hash,
                  error != nil ? error.localizedDescription.UTF8String : "unknown error");
        return GPU_NULL_HANDLE;
    }
    if (reflect) {
        os_unfair_lock_lock(&s.lock);
        if (!cs->layouts_known)
            fill_layouts(*cs, reflection.bindings);
        os_unfair_lock_unlock(&s.lock);
    }
    archive_add_compute(b, d);
    b.pipelines_created.fetch_add(1);
    MetalPipelineHandle *h = new (std::nothrow) MetalPipelineHandle{};
    if (h == nullptr)
        return GPU_NULL_HANDLE;
    h->compute = state;
    h->layouts[0] = layout_of(cs, 0);
    h->layouts[1] = layout_of(cs, 1);
    return (gpu_pipeline_handle)(void *)h;
}

s_gpu_pipeline *op_pipeline_adopt(s_gpu_backend *, gpu_pipeline_handle handle, gpu_pipeline_layout, uint32_t bind_point)
{
    MetalPipelineHandle *h = reinterpret_cast<MetalPipelineHandle *>(handle);
    if (h == nullptr || bind_point != k_gpu_bind_compute)
        return nullptr; // render pipelines are never bare handles (no pipeline libraries)
    MetalPipeline *p = new (std::nothrow) MetalPipeline{};
    if (p == nullptr)
        return nullptr;
    p->bind_point = k_gpu_bind_compute;
    p->compute = h->compute;
    p->layouts[0][0] = h->layouts[0];
    p->layouts[0][1] = h->layouts[1];
    p->threads = k_metal_compute_threads;
    delete h;
    return reinterpret_cast<s_gpu_pipeline *>(p);
}

void op_pipeline_destroy(s_gpu_backend *, s_gpu_pipeline *pipeline) { delete metal_pipeline(pipeline); }

gpu_bind_layout op_pipeline_bind_layout(const s_gpu_backend *, const s_gpu_pipeline *pipeline, uint32_t set)
{
    if (pipeline == nullptr || !metal_pipeline(pipeline)->xenos)
        return GPU_NULL_HANDLE;
    return set == XE_SET_CONSTANTS ? (gpu_bind_layout)k_metal_bind_layout_constants
           : set == XE_SET_TEXTURES ? (gpu_bind_layout)k_metal_bind_layout_textures : GPU_NULL_HANDLE;
}

uint32_t op_pipeline_vertex_streams(const s_gpu_backend *, const s_gpu_pipeline *) { return 0; }

// caps.pipeline_library 0: no parts are made; the frontend builds whole pipelines (graphics_pipeline_create_stages).
gpu_pipeline_handle op_pipeline_library_vertex_input(s_gpu_backend *, const s_gpu_graphics_state *, uint32_t)
{
    return GPU_NULL_HANDLE;
}
gpu_pipeline_handle op_pipeline_library_pre_rasterization(s_gpu_backend *, const s_gpu_shader_stage *, uint32_t,
                                                          gpu_pipeline_layout, const s_gpu_graphics_state *, uint32_t)
{
    return GPU_NULL_HANDLE;
}
gpu_pipeline_handle op_pipeline_library_fragment_shader(s_gpu_backend *, gpu_shader, gpu_pipeline_layout, uint32_t)
{
    return GPU_NULL_HANDLE;
}
gpu_pipeline_handle op_pipeline_library_fragment_output(s_gpu_backend *, const s_gpu_graphics_state *)
{
    return GPU_NULL_HANDLE;
}
// Also how the frontend drops a compute handle it did not adopt (xe_compute_pipeline).
void op_pipeline_library_destroy(s_gpu_backend *, gpu_pipeline_handle library)
{
    delete reinterpret_cast<MetalPipelineHandle *>(library);
}
s_gpu_pipeline *op_pipeline_link(s_gpu_backend *, const gpu_pipeline_handle[4], gpu_pipeline_layout,
                                 const s_gpu_graphics_state *, uint32_t)
{
    return nullptr;
}
gpu_pipeline_handle op_pipeline_link_handle(s_gpu_backend *, const gpu_pipeline_handle[4], gpu_pipeline_layout, uint32_t)
{
    return GPU_NULL_HANDLE;
}
// A compute handle swapped into a compute pipeline (the old state is kept until the frame is done).
void op_pipeline_replace(s_gpu_backend *gpu, s_gpu_pipeline *pipeline, gpu_pipeline_handle handle)
{
    MetalPipelineHandle *h = reinterpret_cast<MetalPipelineHandle *>(handle);
    MetalPipeline *p = metal_pipeline(pipeline);
    if (h == nullptr || p == nullptr)
        return;
    if (p->bind_point == k_gpu_bind_compute && h->compute != nil) {
        metal_retire_object(metal(gpu), p->compute);
        p->compute = h->compute;
        p->layouts[0][0] = h->layouts[0];
        p->layouts[0][1] = h->layouts[1];
    }
    delete h;
}

// Whole pipelines keyed on the full state (caps.extended_dynamic_state 0, caps.pipeline_library 0).
void op_graphics_state_static_key(const s_gpu_backend *, const s_gpu_graphics_state *state, s_gpu_graphics_state *out)
{
    *out = *state;
}

} // namespace

void metal_pipeline_fill_ops(s_gpu_backend_ops &o)
{
    o.pack_shader_module = op_pack_shader_module;
    o.pack_xenos_module = op_pack_xenos_module;
    o.pack_release = op_pack_release;
    o.pack_graphics_pipeline = op_pack_graphics_pipeline;
    o.pack_compute_pipeline = op_pack_compute_pipeline;
    o.xenos_layout = op_xenos_layout;
    o.graphics_pipeline_create_stages = op_graphics_pipeline_create_stages;
    o.compute_pipeline_create_handle = op_compute_pipeline_create_handle;
    o.pipeline_adopt = op_pipeline_adopt;
    o.pipeline_destroy = op_pipeline_destroy;
    o.pipeline_bind_layout = op_pipeline_bind_layout;
    o.pipeline_vertex_streams = op_pipeline_vertex_streams;
    o.pipeline_library_vertex_input = op_pipeline_library_vertex_input;
    o.pipeline_library_pre_rasterization = op_pipeline_library_pre_rasterization;
    o.pipeline_library_fragment_shader = op_pipeline_library_fragment_shader;
    o.pipeline_library_fragment_output = op_pipeline_library_fragment_output;
    o.pipeline_library_destroy = op_pipeline_library_destroy;
    o.pipeline_link = op_pipeline_link;
    o.pipeline_link_handle = op_pipeline_link_handle;
    o.pipeline_replace = op_pipeline_replace;
    o.graphics_state_static_key = op_graphics_state_static_key;
}

void metal_pipeline_shutdown(MetalBackend &b)
{
    MetalPipelineState *s = b.pipeline_state;
    if (s == nullptr)
        return;
    s->prewarm_cancel.store(1);
    dispatch_group_wait(s->prewarm_group, DISPATCH_TIME_FOREVER); // its blocks use the backend
    if (s->queue != nullptr) {
        MetalBackend *backend = &b;
        dispatch_sync(s->queue, ^{ archive_serialize(*backend, *backend->pipeline_state); });
    }
    for (auto &entry : s->modules)
        delete entry.second;
    s->modules.clear();
    b.pipeline_state = nullptr;
    delete s;
}
