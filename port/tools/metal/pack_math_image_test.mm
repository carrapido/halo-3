#include "../../sdk/d3d/metal_pipeline.mm"

#include <algorithm>
#include <math.h>
#include <random>
#include <stdarg.h>

#include "../../sdk/d3d/metal_pack_bind.h"
#include "pack_test_support.h"
#include "synthetic_pack.h"

void metal_log(const MetalBackend &, const char *format, ...)
{
    va_list arguments;
    va_start(arguments, format);
    vprintf(format, arguments);
    va_end(arguments);
    printf("\n");
}

namespace {

constexpr uint32_t k_target_size = 64, k_seeds = 4, k_channels = 4, k_buckets = 4, k_worst_modules = 20;
constexpr uint32_t k_texture_size = 64, k_texture_layers = 6, k_texture_variants = 4;
constexpr uint32_t k_least_buffer_bytes = 256, k_material_parameters_binding = 10;
constexpr int32_t k_half_infinity = 0x7c00;
constexpr const char *k_reference_mode = "safe+precise";
constexpr char k_power_separator = '+';

struct ColorFormat {
    const char *name;
    MTLPixelFormat pixel_format;
    uint32_t pixel_bytes;
    int32_t greatest;
};

constexpr ColorFormat k_formats[] = {
    {"r16g16b16a16_unorm", MTLPixelFormatRGBA16Unorm, 8, 65535},
    {"b8g8r8a8_unorm", MTLPixelFormatBGRA8Unorm, 4, 255},
    {"r16g16b16a16_sfloat", MTLPixelFormatRGBA16Float, 8, k_half_infinity - 1},
};
constexpr uint32_t k_format_count = 3, k_float_format = 2;

using Units = std::vector<int32_t>;

struct Difference {
    uint64_t pixels = 0, differing_pixels = 0;
    uint64_t values_in_bucket[k_buckets] = {};
    uint32_t greatest[k_channels] = {};
    double sum[k_channels] = {};
};

struct NonFinitePixels {
    uint64_t reference_only = 0, other_only = 0, both = 0;
};

struct ModeResult {
    std::string mode;
    std::string failure;
    uint64_t repeat_differences = 0;
    NonFinitePixels non_finite;
    Difference formats[k_format_count];
};

struct ModuleResult {
    uint64_t hash = 0;
    std::string failure;
    bool has_pack_options = false;
    uint64_t reference_repeat_differences = 0;
    bool is_flat[k_format_count] = {};
    uint64_t values = 0, unsaturated_values[k_format_count] = {};
    std::vector<ModeResult> modes;
};

using Modes = std::vector<std::string>;

struct Drawing {
    std::string failure;
    id<MTLRenderPipelineState> pipelines[k_format_count];
    MetalPackLayout layout;
    NSArray<id<MTLBinding>> *bindings;
    NSSet<NSString *> *compared;
    uint32_t color_outputs = 0;
};

struct Inputs {
    MetalPackGroup group;
    NSMutableArray<id<MTLBuffer>> *buffers = [NSMutableArray array];
    std::vector<float> planes;
};

struct Picture {
    bool is_drawn = true;
    Units formats[k_format_count];
};

struct ModuleOptions {
    std::vector<s_shader_pack_microcode> microcodes;
};

class Random {
public:
    explicit Random(uint64_t seed) : engine_((uint32_t)(seed ^ seed >> 32)) {}
    uint32_t bits() { return (uint32_t)engine_(); }
    float between(float least, float greatest) { return least + (greatest - least) * (float)(bits() >> 8) * 0x1p-24f; }

private:
    std::mt19937 engine_;
};

std::vector<ModuleResult> measure_pack(s_shader_pack *pack, const Modes &modes);
MetalBackend *make_backend(const std::string &mode);
std::vector<ModuleOptions> options_by_module(const s_shader_pack *pack);
ModuleResult measure_module(uint64_t hash, const ModuleOptions &options, MetalBackend &reference,
                            const std::vector<MetalBackend *> &others, const Modes &modes);
Drawing make_drawing(MetalBackend &b, uint64_t hash);
NSSet<NSString *> *compared_members(NSString *source);
std::string make_pipelines(Drawing &drawing, MetalBackend &b, NSString *source, NSString *name);
id<MTLFunction> make_interpolants(const MetalStageInterface &inputs);
bool make_inputs(Inputs &inputs, const Drawing &drawing, const ModuleOptions &options, uint64_t hash, uint32_t seed);
bool write_input(Inputs &inputs, MTLStructMember *member, bool is_compared, const ModuleOptions &options,
                 Random &random, uint32_t seed);
id<MTLBuffer> make_constants(MTLStructMember *member, const ModuleOptions &options, Random &random, uint32_t seed);
float plausible_value(Random &random);
void write_integers(MTLStructType *type, uint8_t *bytes, Random &random);
void write_integer_array(MTLArrayType *array, uint8_t *bytes, Random &random);
uint32_t integer_components(MTLDataType type);
void write_pack_options(const ModuleOptions &options, uint8_t *bytes, size_t size, uint32_t seed);
id<MTLTexture> sampled_texture(MTLTextureType type, uint32_t variant);
id<MTLTexture> make_texture(MTLTextureType type, uint32_t variant);
bool has_texture_levels();
std::vector<uint8_t> texture_level(uint32_t size, uint32_t layers, uint32_t variant);
id<MTLTexture> depth_texture();
id<MTLSamplerState> linear_sampler(bool is_comparison);
Picture draw(const Drawing &drawing, const std::vector<Inputs> &inputs);
MTLRenderPassDescriptor *make_pass(const ColorFormat &format, uint32_t color_outputs);
id<MTLTexture> target_texture(const ColorFormat &format, uint32_t output);
bool draw_inputs(const Drawing &drawing, uint32_t format, const Inputs &inputs, MTLRenderPassDescriptor *pass);
void append_units(Units &units, id<MTLTexture> texture, const ColorFormat &format);
void append_unorm8_bgra(Units &units, const uint8_t *pixel);
int32_t half_units(uint16_t bits);
void describe_reference(ModuleResult &result, const Picture &picture);
bool is_flat(const Units &units);
uint64_t repeat_differences(const Picture &first, const Picture &second);
ModeResult compare(const std::string &mode, const Drawing &drawing, const Picture &reference,
                   const std::vector<Inputs> &inputs);
std::vector<bool> add_non_finite(NonFinitePixels &pixels, const Units &reference, const Units &other);
bool is_finite_pixel(const int32_t *pixel);
void add_difference(Difference &difference, const Units &reference, const Units &other,
                    const std::vector<bool> &excluded);
uint32_t bucket_of(uint32_t units);

struct ModeName {
    std::string math, power;
};

ModeName mode_name(const std::string &mode);

std::vector<ModuleResult> measure_pack(s_shader_pack *pack, const Modes &modes)
{
    MetalBackend *reference = make_backend(k_reference_mode);
    std::vector<MetalBackend *> others;
    for (const std::string &mode : modes)
        others.push_back(make_backend(mode));
    const std::vector<ModuleOptions> options = options_by_module(pack);
    std::vector<ModuleResult> results;
    for (uint32_t i = 0; i < shader_pack_module_count(pack); i++)
        @autoreleasepool {
            const uint64_t hash = shader_pack_module_hash(pack, i);
            const MetalShaderModule *module = pack_module(*reference, hash);
            if (module != nullptr && module->type == MTLFunctionTypeFragment)
                results.push_back(measure_module(hash, options[i], *reference, others, modes));
        }
    return results;
}

MetalBackend *make_backend(const std::string &mode)
{
    const ModeName name = mode_name(mode);
    setenv("HALO3_METAL_MATH", name.math.c_str(), 1);
    setenv("HALO3_METAL_POWER", name.power.c_str(), 1);
    MetalBackend *backend = new MetalBackend{};
    backend->device = g_device;
    expect(name.math == pstate(*backend).math->name, "the backend compiles in " + name.math);
    expect(metal_power_function(name.power.c_str()) == pstate(*backend).power, "the backend's powers follow " + mode);
    return backend;
}

ModeName mode_name(const std::string &mode)
{
    const size_t separator = mode.find(k_power_separator);
    if (separator == std::string::npos)
        return {mode, ""};
    return {mode.substr(0, separator), mode.substr(separator + 1)};
}

std::vector<ModuleOptions> options_by_module(const s_shader_pack *pack)
{
    std::vector<ModuleOptions> options(shader_pack_module_count(pack));
    for (uint32_t i = 0; i < shader_pack_microcode_count(pack); i++) {
        s_shader_pack_microcode microcode;
        s_shader_pack_shader_info shader;
        if (!shader_pack_get_microcode(pack, i, &microcode) || microcode.stage != k_shader_pack_stage_pixel ||
            !shader_pack_get_shader(pack, microcode.shader_index, &shader))
            continue;
        const bool has_options =
            std::any_of(microcode.gathers, microcode.gathers + microcode.gather_count,
                        [](const s_shader_pack_file_gather &g) { return g.source == k_shader_pack_gather_const; });
        if (has_options)
            options[shader.module_index].microcodes.push_back(microcode);
    }
    return options;
}

ModuleResult measure_module(uint64_t hash, const ModuleOptions &options, MetalBackend &reference,
                            const std::vector<MetalBackend *> &others, const Modes &modes)
{
    ModuleResult result;
    result.hash = hash;
    result.has_pack_options = !options.microcodes.empty();
    const Drawing drawing = make_drawing(reference, hash);
    result.failure = drawing.failure;
    if (!result.failure.empty())
        return result;
    std::vector<Inputs> inputs(k_seeds);
    for (uint32_t seed = 0; seed < k_seeds; seed++)
        if (!make_inputs(inputs[seed], drawing, options, hash, seed))
            result.failure = "an argument the tool cannot bind";
    if (!result.failure.empty())
        return result;
    const Picture picture = draw(drawing, inputs), repeat = draw(drawing, inputs);
    if (!picture.is_drawn || !repeat.is_drawn) {
        result.failure = "the GPU refuses its draw";
        return result;
    }
    result.reference_repeat_differences = repeat_differences(picture, repeat);
    describe_reference(result, picture);
    for (size_t i = 0; i < others.size(); i++)
        result.modes.push_back(compare(modes[i], make_drawing(*others[i], hash), picture, inputs));
    return result;
}

Drawing make_drawing(MetalBackend &b, uint64_t hash)
{
    Drawing drawing;
    NSString *source = pack_module_source(b, *pack_module(b, hash)), *name = function_name(hash);
    if (source == nil) {
        drawing.failure = "the game refuses its shape";
        return drawing;
    }
    drawing.color_outputs = metal_stage_interface(source, [name stringByAppendingString:@"_out"]).color_outputs;
    if (drawing.color_outputs == 0) {
        drawing.failure = "no color output";
        return drawing;
    }
    drawing.compared = compared_members(source);
    drawing.failure = make_pipelines(drawing, b, source, name);
    return drawing;
}

NSSet<NSString *> *compared_members(NSString *source)
{
    NSRegularExpression *comparison = [NSRegularExpression
        regularExpressionWithPattern:@"spvDepthCast\\(\\w+\\.(\\w+)\\)\\.sample_compare\\(\\w+\\.(\\w+)"
                             options:0
                               error:nil];
    NSMutableSet<NSString *> *members = [NSMutableSet set];
    for (NSTextCheckingResult *match in [comparison matchesInString:source options:0
                                                              range:NSMakeRange(0, source.length)]) {
        [members addObject:[source substringWithRange:[match rangeAtIndex:1]]];
        [members addObject:[source substringWithRange:[match rangeAtIndex:2]]];
    }
    return members;
}

std::string make_pipelines(Drawing &drawing, MetalBackend &b, NSString *source, NSString *name)
{
    NSError *error = nil;
    MTLRenderPipelineDescriptor *descriptor = [MTLRenderPipelineDescriptor new];
    descriptor.vertexFunction =
        make_interpolants(metal_stage_interface(source, [name stringByAppendingString:@"_in"]));
    descriptor.fragmentFunction =
        [new_pack_library(b, source, &error) newFunctionWithName:name
                                                  constantValues:metal_pack_constant_values({})
                                                           error:&error];
    if (descriptor.fragmentFunction == nil)
        return reason_of(error);
    for (uint32_t f = 0; f < k_format_count; f++) {
        for (uint32_t i = 0; i < GPU_MAX_COLOR_ATTACHMENTS; i++)
            if ((drawing.color_outputs & (1u << i)) != 0)
                descriptor.colorAttachments[i].pixelFormat = k_formats[f].pixel_format;
        MTLAutoreleasedRenderPipelineReflection reflection = nil;
        drawing.pipelines[f] = new_render_state(b, descriptor, true, &reflection, &error);
        if (drawing.pipelines[f] == nil)
            return reason_of(error);
        drawing.bindings = reflection.fragmentBindings;
    }
    drawing.layout = metal_pack_layout(drawing.bindings, k_metal_pack_fragment_arguments);
    return metal_pack_layout_fits(drawing.layout) ? "" : k_argument_buffer_overflow;
}

id<MTLFunction> make_interpolants(const MetalStageInterface &inputs)
{
    static NSMutableDictionary<NSString *, id<MTLFunction>> *made = [NSMutableDictionary dictionary];
    NSMutableString *members = [NSMutableString string], *writes = [NSMutableString string];
    for (uint32_t location = 0; location < k_metal_stage_locations; location++) {
        const uint32_t components = inputs.components[location];
        if (components == 0)
            continue;
        [members appendString:metal_stage_padding_member(location, components)];
        [writes appendFormat:@"    out.h3_pad_locn%u = plane(planes + %u, corner).%@;\n", location, location * 3,
                             [@"xyzw" substringToIndex:components]];
    }
    NSString *source = [NSString stringWithFormat:@R"(
struct interpolants_out
{
    float4 position [[position]];%@
};
static float4 plane(constant float4 *terms, float2 corner)
{
    return terms[0] + terms[1] * corner.x + terms[2] * corner.y;
}
vertex interpolants_out interpolants(uint index [[vertex_id]], constant float4 *planes [[buffer(0)]])
{
    const float2 corner = float2((index << 1) & 2, index & 2);
    interpolants_out out = {};
    out.position = float4(corner * 2.0 - 1.0, 0.0, 1.0);
%@    return out;
}
)",
                                                  members, writes];
    if (made[source] == nil)
        made[source] = make_function(source, @"interpolants");
    return made[source];
}

bool make_inputs(Inputs &inputs, const Drawing &drawing, const ModuleOptions &options, uint64_t hash, uint32_t seed)
{
    Random random(hash + seed * 0x9e3779b97f4a7c15ull);
    metal_pack_group_reset(inputs.group);
    for (uint32_t i = 0; i < k_metal_stage_locations * 3 * k_channels; i++)
        inputs.planes.push_back(random.between(-1.0f, 1.0f));
    for (id<MTLBinding> binding in drawing.bindings) {
        if (binding.type != MTLBindingTypeBuffer || binding.index != k_metal_pack_fragment_arguments)
            return false;
        for (MTLStructMember *member in ((id<MTLBufferBinding>)binding).bufferStructType.members)
            if (!write_input(inputs, member, [drawing.compared containsObject:member.name], options, random, seed))
                return false;
    }
    return true;
}

bool write_input(Inputs &inputs, MTLStructMember *member, bool is_compared, const ModuleOptions &options,
                 Random &random, uint32_t seed)
{
    const uint32_t slot = (uint32_t)member.argumentIndex;
    if (member.dataType == MTLDataTypePointer) {
        id<MTLBuffer> buffer = make_constants(member, options, random, seed);
        [inputs.buffers addObject:buffer];
        return metal_pack_group_write(inputs.group, slot, buffer.gpuAddress, buffer);
    }
    if (member.dataType == MTLDataTypeTexture) {
        const uint32_t variant = random.bits();
        id<MTLTexture> texture =
            is_compared ? depth_texture() : sampled_texture(member.textureReferenceType.textureType, variant);
        return texture != nil && metal_pack_group_write(inputs.group, slot, texture.gpuResourceID._impl, texture);
    }
    return member.dataType == MTLDataTypeSampler &&
           metal_pack_group_write(inputs.group, slot, linear_sampler(is_compared).gpuResourceID._impl, nil);
}

id<MTLBuffer> make_constants(MTLStructMember *member, const ModuleOptions &options, Random &random, uint32_t seed)
{
    const size_t size = std::max<size_t>(member.pointerType.dataSize, k_least_buffer_bytes);
    id<MTLBuffer> buffer = [g_device newBufferWithLength:size options:MTLResourceStorageModeShared];
    float *values = (float *)buffer.contents;
    for (size_t i = 0; i < size / sizeof(float); i++)
        values[i] = plausible_value(random);
    write_integers(member.pointerType.elementStructType, (uint8_t *)buffer.contents, random);
    if (member.argumentIndex == k_material_parameters_binding)
        write_pack_options(options, (uint8_t *)buffer.contents, size, seed);
    return buffer;
}

float plausible_value(Random &random)
{
    const uint32_t kind = random.bits() >> 24;
    if (kind < 160)
        return random.between(0.0f, 1.0f);
    return kind < 224 ? random.between(-1.0f, 1.0f) : random.between(0.0f, 16.0f);
}

void write_integers(MTLStructType *type, uint8_t *bytes, Random &random)
{
    for (MTLStructMember *member in type.members) {
        uint8_t *at = bytes + member.offset;
        if (member.dataType == MTLDataTypeStruct)
            write_integers(member.structType, at, random);
        else if (member.dataType == MTLDataTypeArray)
            write_integer_array(member.arrayType, at, random);
        for (uint32_t i = 0; i < integer_components(member.dataType); i++)
            ((uint32_t *)at)[i] = random.bits() >> 30;
    }
}

void write_integer_array(MTLArrayType *array, uint8_t *bytes, Random &random)
{
    for (NSUInteger element = 0; element < array.arrayLength; element++) {
        uint8_t *at = bytes + element * array.stride;
        if (array.elementType == MTLDataTypeStruct)
            write_integers(array.elementStructType, at, random);
        for (uint32_t i = 0; i < integer_components(array.elementType); i++)
            ((uint32_t *)at)[i] = random.bits() >> 30;
    }
}

uint32_t integer_components(MTLDataType type)
{
    if (type >= MTLDataTypeInt && type <= MTLDataTypeInt4)
        return (uint32_t)(type - MTLDataTypeInt) + 1;
    return type >= MTLDataTypeUInt && type <= MTLDataTypeUInt4 ? (uint32_t)(type - MTLDataTypeUInt) + 1 : 0;
}

void write_pack_options(const ModuleOptions &options, uint8_t *bytes, size_t size, uint32_t seed)
{
    if (options.microcodes.empty())
        return;
    const s_shader_pack_microcode &microcode = options.microcodes[seed % options.microcodes.size()];
    for (uint32_t i = 0; i < microcode.gather_count; i++) {
        const s_shader_pack_file_gather &gather = microcode.gathers[i];
        const uint32_t value = gather.register_index;
        if (gather.source == k_shader_pack_gather_const && gather.buffer == SHADER_PACK_GATHER_MATERIAL_PARAMETERS &&
            gather.dst_offset + sizeof(value) <= size)
            memcpy(bytes + gather.dst_offset, &value, sizeof(value));
    }
}

id<MTLTexture> sampled_texture(MTLTextureType type, uint32_t variant)
{
    static std::map<std::pair<NSUInteger, uint32_t>, id<MTLTexture>> made;
    id<MTLTexture> __strong &texture = made[{type, variant % k_texture_variants}];
    if (texture == nil)
        texture = make_texture(type, variant % k_texture_variants);
    return texture;
}

id<MTLTexture> make_texture(MTLTextureType type, uint32_t variant)
{
    const bool is_volume = type == MTLTextureType3D, is_array = type == MTLTextureType2DArray;
    if (!is_volume && !is_array && type != MTLTextureType2D && type != MTLTextureTypeCube)
        return nil;
    MTLTextureDescriptor *descriptor = [MTLTextureDescriptor new];
    descriptor.textureType = type;
    descriptor.pixelFormat = MTLPixelFormatRGBA8Unorm;
    descriptor.width = descriptor.height = k_texture_size;
    descriptor.depth = is_volume ? k_texture_layers : 1;
    descriptor.arrayLength = is_array ? k_texture_layers : 1;
    descriptor.mipmapLevelCount = is_volume || !has_texture_levels() ? 1 : 1 + (NSUInteger)log2(k_texture_size);
    descriptor.storageMode = MTLStorageModeShared;
    id<MTLTexture> texture = [g_device newTextureWithDescriptor:descriptor];
    const uint32_t slices = is_array || type == MTLTextureTypeCube ? k_texture_layers : 1;
    for (uint32_t level = 0; level < descriptor.mipmapLevelCount; level++) {
        const uint32_t size = k_texture_size >> level;
        const std::vector<uint8_t> texels = texture_level(size, k_texture_layers, variant);
        for (uint32_t slice = 0; slice < slices; slice++)
            [texture replaceRegion:MTLRegionMake3D(0, 0, 0, size, size, descriptor.depth)
                       mipmapLevel:level
                             slice:slice
                         withBytes:texels.data() + slice * size * size * k_channels
                       bytesPerRow:size * k_channels
                     bytesPerImage:is_volume ? size * size * k_channels : 0];
    }
    return texture;
}

bool has_texture_levels() { return getenv("HALO3_MATH_IMAGE_MIPS") != nullptr; }

std::vector<uint8_t> texture_level(uint32_t size, uint32_t layers, uint32_t variant)
{
    std::vector<uint8_t> texels;
    Random random(variant);
    for (uint32_t layer = 0; layer < layers; layer++) {
        float waves[k_channels][3];
        for (float(&wave)[3] : waves)
            for (float &term : wave)
                term = roundf(random.between(1.0f, 5.0f));
        for (uint32_t i = 0; i < size * size; i++)
            for (const float(&wave)[3] : waves) {
                const float u = ((float)(i % size) + 0.5f) / (float)size, v = ((float)(i / size) + 0.5f) / (float)size;
                const float angle = 2.0f * (float)M_PI * (wave[0] * u + wave[1] * v) + wave[2];
                texels.push_back((uint8_t)lroundf(127.5f + 127.5f * sinf(angle)));
            }
    }
    return texels;
}

id<MTLTexture> depth_texture()
{
    static id<MTLTexture> texture;
    if (texture != nil)
        return texture;
    MTLTextureDescriptor *descriptor =
        [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatDepth32Float
                                                           width:k_texture_size
                                                          height:k_texture_size
                                                       mipmapped:NO];
    descriptor.storageMode = MTLStorageModeShared;
    texture = [g_device newTextureWithDescriptor:descriptor];
    const std::vector<uint8_t> texels = texture_level(k_texture_size, 1, 0);
    std::vector<float> depths;
    for (size_t i = 0; i < texels.size(); i += k_channels)
        depths.push_back((float)texels[i] / 255.0f);
    [texture replaceRegion:MTLRegionMake2D(0, 0, k_texture_size, k_texture_size)
               mipmapLevel:0
                 withBytes:depths.data()
               bytesPerRow:k_texture_size * sizeof(float)];
    return texture;
}

id<MTLSamplerState> linear_sampler(bool is_comparison)
{
    static id<MTLSamplerState> samplers[2];
    id<MTLSamplerState> __strong &sampler = samplers[is_comparison ? 1 : 0];
    if (sampler == nil) {
        MTLSamplerDescriptor *descriptor = [MTLSamplerDescriptor new];
        descriptor.minFilter = descriptor.magFilter = MTLSamplerMinMagFilterLinear;
        descriptor.mipFilter = MTLSamplerMipFilterLinear;
        descriptor.sAddressMode = descriptor.tAddressMode = descriptor.rAddressMode = MTLSamplerAddressModeRepeat;
        descriptor.compareFunction = is_comparison ? MTLCompareFunctionLessEqual : MTLCompareFunctionNever;
        descriptor.supportArgumentBuffers = YES;
        sampler = [g_device newSamplerStateWithDescriptor:descriptor];
    }
    return sampler;
}

Picture draw(const Drawing &drawing, const std::vector<Inputs> &inputs)
{
    Picture picture;
    for (uint32_t f = 0; f < k_format_count; f++) {
        MTLRenderPassDescriptor *pass = make_pass(k_formats[f], drawing.color_outputs);
        for (const Inputs &seeded : inputs) {
            picture.is_drawn &= draw_inputs(drawing, f, seeded, pass);
            for (uint32_t i = 0; i < GPU_MAX_COLOR_ATTACHMENTS; i++)
                if ((drawing.color_outputs & (1u << i)) != 0)
                    append_units(picture.formats[f], pass.colorAttachments[i].texture, k_formats[f]);
        }
    }
    return picture;
}

MTLRenderPassDescriptor *make_pass(const ColorFormat &format, uint32_t color_outputs)
{
    MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor renderPassDescriptor];
    for (uint32_t i = 0; i < GPU_MAX_COLOR_ATTACHMENTS; i++) {
        if ((color_outputs & (1u << i)) == 0)
            continue;
        pass.colorAttachments[i].texture = target_texture(format, i);
        pass.colorAttachments[i].loadAction = MTLLoadActionClear;
        pass.colorAttachments[i].storeAction = MTLStoreActionStore;
    }
    return pass;
}

id<MTLTexture> target_texture(const ColorFormat &format, uint32_t output)
{
    static std::map<std::pair<NSUInteger, uint32_t>, id<MTLTexture>> made;
    id<MTLTexture> __strong &texture = made[{format.pixel_format, output}];
    if (texture == nil) {
        MTLTextureDescriptor *descriptor =
            [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:format.pixel_format
                                                               width:k_target_size
                                                              height:k_target_size
                                                           mipmapped:NO];
        descriptor.usage = MTLTextureUsageRenderTarget;
        descriptor.storageMode = MTLStorageModeShared;
        texture = [g_device newTextureWithDescriptor:descriptor];
    }
    return texture;
}

bool draw_inputs(const Drawing &drawing, uint32_t format, const Inputs &inputs, MTLRenderPassDescriptor *pass)
{
    static MetalPackResidency residency;
    id<MTLCommandBuffer> commands = [g_queue commandBuffer];
    id<MTLRenderCommandEncoder> encoder = [commands renderCommandEncoderWithDescriptor:pass];
    [encoder setRenderPipelineState:drawing.pipelines[format]];
    [encoder setVertexBytes:inputs.planes.data() length:inputs.planes.size() * sizeof(float) atIndex:0];
    metal_pack_begin_encoder(residency);
    metal_pack_bind_fragment(encoder, residency, drawing.layout, inputs.group);
    [encoder drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
    [encoder endEncoding];
    [commands commit];
    [commands waitUntilCompleted];
    return commands.status == MTLCommandBufferStatusCompleted;
}

void append_units(Units &units, id<MTLTexture> texture, const ColorFormat &format)
{
    const uint32_t values = k_target_size * k_target_size * k_channels;
    std::vector<uint8_t> bytes(k_target_size * k_target_size * format.pixel_bytes);
    [texture getBytes:bytes.data() bytesPerRow:k_target_size * format.pixel_bytes
           fromRegion:MTLRegionMake2D(0, 0, k_target_size, k_target_size) mipmapLevel:0];
    if (format.pixel_format == MTLPixelFormatBGRA8Unorm) {
        for (uint32_t i = 0; i < values; i += k_channels)
            append_unorm8_bgra(units, bytes.data() + i);
        return;
    }
    const uint16_t *words = (const uint16_t *)bytes.data();
    for (uint32_t i = 0; i < values; i++)
        units.push_back(format.pixel_format == MTLPixelFormatRGBA16Float ? half_units(words[i]) : words[i]);
}

void append_unorm8_bgra(Units &units, const uint8_t *pixel)
{
    units.insert(units.end(), {pixel[2], pixel[1], pixel[0], pixel[3]});
}

int32_t half_units(uint16_t bits)
{
    const int32_t magnitude = bits & 0x7fff;
    return (bits & 0x8000) != 0 ? -magnitude : magnitude;
}

void describe_reference(ModuleResult &result, const Picture &picture)
{
    result.values = picture.formats[0].size();
    for (uint32_t f = 0; f < k_format_count; f++) {
        const Units &units = picture.formats[f];
        result.is_flat[f] = is_flat(units);
        result.unsaturated_values[f] =
            (uint64_t)std::count_if(units.begin(), units.end(), [f](int32_t value) {
                return value != 0 && abs(value) < k_formats[f].greatest;
            });
    }
}

bool is_flat(const Units &units)
{
    constexpr size_t k_target_values = k_target_size * k_target_size * k_channels;
    for (size_t target = 0; target < units.size(); target += k_target_values)
        for (size_t i = target + k_channels; i < target + k_target_values; i++)
            if (units[i] != units[i - k_channels])
                return false;
    return true;
}

uint64_t repeat_differences(const Picture &first, const Picture &second)
{
    uint64_t pixels = 0;
    for (uint32_t f = 0; f < k_format_count; f++) {
        const Units &a = first.formats[f], &b = second.formats[f];
        for (size_t i = 0; i < a.size(); i += k_channels)
            pixels += std::equal(&a[i], &a[i] + k_channels, &b[i]) ? 0 : 1;
    }
    return pixels;
}

ModeResult compare(const std::string &mode, const Drawing &drawing, const Picture &reference,
                   const std::vector<Inputs> &inputs)
{
    ModeResult result;
    result.mode = mode;
    result.failure = drawing.failure;
    if (!result.failure.empty())
        return result;
    const Picture picture = draw(drawing, inputs), repeat = draw(drawing, inputs);
    if (!picture.is_drawn || !repeat.is_drawn) {
        result.failure = "the GPU refuses its draw";
        return result;
    }
    result.repeat_differences = repeat_differences(picture, repeat);
    const std::vector<bool> excluded =
        add_non_finite(result.non_finite, reference.formats[k_float_format], picture.formats[k_float_format]);
    for (uint32_t f = 0; f < k_format_count; f++)
        add_difference(result.formats[f], reference.formats[f], picture.formats[f], excluded);
    return result;
}

std::vector<bool> add_non_finite(NonFinitePixels &pixels, const Units &reference, const Units &other)
{
    std::vector<bool> excluded;
    for (size_t i = 0; i < reference.size(); i += k_channels) {
        const bool is_reference_finite = is_finite_pixel(&reference[i]), is_other_finite = is_finite_pixel(&other[i]);
        excluded.push_back(!is_reference_finite || !is_other_finite);
        pixels.reference_only += !is_reference_finite && is_other_finite;
        pixels.other_only += is_reference_finite && !is_other_finite;
        pixels.both += !is_reference_finite && !is_other_finite;
    }
    return excluded;
}

bool is_finite_pixel(const int32_t *pixel)
{
    return std::all_of(pixel, pixel + k_channels, [](int32_t value) { return abs(value) < k_half_infinity; });
}

void add_difference(Difference &difference, const Units &reference, const Units &other,
                    const std::vector<bool> &excluded)
{
    for (size_t pixel = 0; pixel < excluded.size(); pixel++) {
        if (excluded[pixel])
            continue;
        bool is_different = false;
        for (uint32_t channel = 0; channel < k_channels; channel++) {
            const size_t at = pixel * k_channels + channel;
            const uint32_t units = (uint32_t)abs(reference[at] - other[at]);
            is_different |= units != 0;
            difference.values_in_bucket[bucket_of(units)]++;
            difference.greatest[channel] = std::max(difference.greatest[channel], units);
            difference.sum[channel] += units;
        }
        difference.pixels++;
        difference.differing_pixels += is_different ? 1 : 0;
    }
}

uint32_t bucket_of(uint32_t units) { return units == 0 ? 0 : units <= 1 ? 1 : units <= 4 ? 2 : 3; }

uint32_t greatest_units(const Difference &difference)
{
    return *std::max_element(difference.greatest, difference.greatest + k_channels);
}

double percent(uint64_t part, uint64_t whole) { return whole != 0 ? 100.0 * (double)part / (double)whole : 0; }

using Results = std::vector<ModuleResult>;

void print_report(const Results &results, const Modes &modes);
void print_reference(const Results &results);
void print_mode(const Results &results, size_t mode);
std::string repeat_note(uint64_t hash, const ModeResult &compared);
std::string mode_summary(const Results &results, size_t mode);
uint32_t failed_modules(const Results &results, size_t mode);
void print_non_finite(const Results &results, size_t mode);
void print_format(const Results &results, size_t mode, uint32_t format);
void print_module(uint64_t hash, const Difference &difference);

void print_report(const Results &results, const Modes &modes)
{
    printf("LIMIT: the constants, textures and interpolants are seeded random values, not the game's. This bounds\n"
           "how sensitive each module's arithmetic is to the math mode; it does not show what the game's frames\n"
           "look like.\n"
           "One unit is one step of the target format (sfloat: one representable half). A pixel with a non-finite\n"
           "half in either mode is counted apart and left out of every format's differences.\n");
    printf(has_texture_levels()
               ? "Textures have mip levels: a derivative taken in a branch some pixels of a quad skip is undefined in\n"
                 "every mode, so a draw may differ from its repetition.\n"
               : "Textures have one level, so the choice of a mip level is not measured (HALO3_MATH_IMAGE_MIPS=1).\n");
    print_reference(results);
    for (size_t mode = 0; mode < modes.size(); mode++)
        print_mode(results, mode);
}

void print_reference(const Results &results)
{
    uint32_t measured = 0, with_options = 0, unstable = 0;
    for (const ModuleResult &result : results) {
        if (!result.failure.empty())
            printf("not measured: %016llx: %s\n", (unsigned long long)result.hash, result.failure.c_str());
        measured += result.failure.empty();
        with_options += result.failure.empty() && result.has_pack_options;
        unstable += result.reference_repeat_differences != 0;
    }
    printf("%u of %zu pixel modules measured, %u seeds, %ux%u targets; %u take their option constants from the pack\n",
           measured, results.size(), k_seeds, k_target_size, k_target_size, with_options);
    printf("%s drawn twice: %u modules differ\n", k_reference_mode, unstable);
    for (uint32_t f = 0; f < k_format_count; f++) {
        uint64_t values = 0, unsaturated = 0;
        uint32_t flat = 0;
        for (const ModuleResult &result : results) {
            values += result.values;
            unsaturated += result.unsaturated_values[f];
            flat += result.is_flat[f];
        }
        printf("%s in %s: %u modules draw flat colors only, %.1f%% of the values are neither 0 nor saturated\n",
               k_reference_mode, k_formats[f].name, flat, percent(unsaturated, values));
    }
}

void print_mode(const Results &results, size_t mode)
{
    const ModuleResult *first = nullptr;
    for (const ModuleResult &result : results) {
        if (!result.failure.empty())
            continue;
        first = &result;
        printf("%s", repeat_note(result.hash, result.modes[mode]).c_str());
    }
    if (first == nullptr)
        return;
    const char *name = first->modes[mode].mode.c_str();
    printf("\n== %s against %s ==\n%s drawn twice: %s\n", name, k_reference_mode, name,
           mode_summary(results, mode).c_str());
    print_non_finite(results, mode);
    for (uint32_t f = 0; f < k_format_count; f++)
        print_format(results, mode, f);
}

std::string repeat_note(uint64_t hash, const ModeResult &compared)
{
    if (compared.failure.empty() && compared.repeat_differences == 0)
        return "";
    char module[24];
    snprintf(module, sizeof(module), ": %016llx: ", (unsigned long long)hash);
    const std::string what = compared.failure.empty()
                                 ? std::to_string(compared.repeat_differences) + " pixels differ between two draws"
                                 : "failed: " + compared.failure;
    return compared.mode + module + what + "\n";
}

std::string mode_summary(const Results &results, size_t mode)
{
    uint32_t unstable = 0;
    for (const ModuleResult &result : results)
        unstable += result.failure.empty() && result.modes[mode].repeat_differences != 0;
    return std::to_string(unstable) + " modules differ, " + std::to_string(failed_modules(results, mode)) + " failed";
}

uint32_t failed_modules(const Results &results, size_t mode)
{
    uint32_t failed = 0;
    for (const ModuleResult &result : results)
        failed += result.failure.empty() && !result.modes[mode].failure.empty();
    return failed;
}

void print_non_finite(const Results &results, size_t mode)
{
    uint32_t reference_only = 0, other_only = 0, any = 0;
    for (const ModuleResult &result : results) {
        if (!result.failure.empty())
            continue;
        const NonFinitePixels &pixels = result.modes[mode].non_finite;
        reference_only += pixels.reference_only != 0;
        other_only += pixels.other_only != 0;
        any += (pixels.reference_only | pixels.other_only | pixels.both) != 0;
        if ((pixels.reference_only | pixels.other_only) != 0)
            printf("non-finite: %016llx: %llu pixels in %s only, %llu in %s only, %llu in both\n",
                   (unsigned long long)result.hash, (unsigned long long)pixels.reference_only, k_reference_mode,
                   (unsigned long long)pixels.other_only, result.modes[mode].mode.c_str(),
                   (unsigned long long)pixels.both);
    }
    printf("non-finite pixels: %u modules have them; finite in %s but not here: %u modules; the reverse: %u modules\n",
           any, k_reference_mode, other_only, reference_only);
}

void print_format(const Results &results, size_t mode, uint32_t format)
{
    std::vector<std::pair<uint64_t, Difference>> modules;
    uint32_t in_bucket[k_buckets] = {}, without_pixels = 0;
    Difference total;
    for (const ModuleResult &result : results) {
        if (!result.failure.empty() || !result.modes[mode].failure.empty())
            continue;
        const Difference &difference = result.modes[mode].formats[format];
        if (difference.pixels == 0) {
            without_pixels++;
            continue;
        }
        modules.push_back({result.hash, difference});
        in_bucket[bucket_of(greatest_units(difference))]++;
        total.pixels += difference.pixels;
        total.differing_pixels += difference.differing_pixels;
        for (uint32_t i = 0; i < k_buckets; i++)
            total.values_in_bucket[i] += difference.values_in_bucket[i];
    }
    const uint64_t values = total.pixels * k_channels, *buckets = total.values_in_bucket;
    printf("\n%s: modules by greatest difference: 0: %u, at most 1: %u, at most 4: %u, more: %u; every pixel "
           "non-finite: %u\n",
           k_formats[format].name, in_bucket[0], in_bucket[1], in_bucket[2], in_bucket[3], without_pixels);
    printf("  %.3f%% of the pixels differ; values: 0: %.3f%%, 1: %.3f%%, 2 to 4: %.3f%%, more: %.3f%%\n",
           percent(total.differing_pixels, total.pixels), percent(buckets[0], values), percent(buckets[1], values),
           percent(buckets[2], values), percent(buckets[3], values));
    std::stable_sort(modules.begin(), modules.end(), [](const auto &a, const auto &b) {
        return greatest_units(a.second) > greatest_units(b.second);
    });
    for (size_t i = 0; i < modules.size() && i < k_worst_modules; i++)
        print_module(modules[i].first, modules[i].second);
}

void print_module(uint64_t hash, const Difference &difference)
{
    printf("  %016llx: %llu of %llu pixels differ, greatest", (unsigned long long)hash,
           (unsigned long long)difference.differing_pixels, (unsigned long long)difference.pixels);
    for (const uint32_t greatest : difference.greatest)
        printf(" %u", greatest);
    printf(", mean");
    for (const double sum : difference.sum)
        printf(" %.4f", difference.pixels != 0 ? sum / (double)difference.pixels : 0);
    printf("\n");
}

constexpr const char *k_transcendental_fragment = R"(
#include <metal_stdlib>
using namespace metal;
struct type_values
{
    float4 scale;
    uint4 options;
};
struct spvDescriptorSetBuffer1
{
    constant type_values* values [[id(10)]];
    texture2d<float> image [[id(100)]];
    sampler image_sampler [[id(200)]];
};
struct @_out
{
    float4 out_var_SV_Target0 [[color(0)]];
    float4 out_var_SV_Target1 [[color(1)]];
};
struct @_in
{
    float3 direction [[user(locn0)]];
    float2 coordinate [[user(locn1)]];
};
fragment @_out @(@_in in [[stage_in]], constant spvDescriptorSetBuffer1& set [[buffer(1)]])
{
    @_out out = {};
    float4 texel = set.image.sample(set.image_sampler, in.coordinate);
    float3 normal = normalize(in.direction + float3(0.0, 0.0, 2.5));
    float4 scale = abs((*set.values).scale) + 0.5;
    out.out_var_SV_Target0 = float4(powr(texel.x + 0.01, scale.x), exp(-texel.y * scale.y), normal.z, 1.0);
    out.out_var_SV_Target1 = float4(sin(in.coordinate * 6.0) * 0.5 + 0.5, normal.xy * 0.5 + 0.5);
    return out;
}
)";

constexpr const char *k_exact_fragment = R"(
#include <metal_stdlib>
using namespace metal;
struct spvDescriptorSetBuffer1
{
    texture2d<float> image [[id(100)]];
};
struct @_out
{
    float4 out_var_SV_Target0 [[color(0)]];
};
fragment @_out @(float4 gl_FragCoord [[position]], constant spvDescriptorSetBuffer1& set [[buffer(1)]])
{
    @_out out = {};
    out.out_var_SV_Target0 = set.image.read(uint2(gl_FragCoord.xy), 0u);
    return out;
}
)";

constexpr const char *k_shadow_fragment = R"(
#include <metal_stdlib>
using namespace metal;
struct spvDescriptorSetBuffer1
{
    texture2d<float> shadow_map [[id(100)]];
    sampler shadow_sampler [[id(200)]];
};
struct @_out
{
    float4 out_var_SV_Target0 [[color(0)]];
};
static depth2d<float> spvDepthCast(texture2d<float> t)
{
    return reinterpret_cast<thread const depth2d<float> &>(t);
}
fragment @_out @(float4 gl_FragCoord [[position]], constant spvDescriptorSetBuffer1& set [[buffer(1)]])
{
    @_out out = {};
    float2 at = floor(gl_FragCoord.xy) / 64.0 + 1.0 / 128.0;
    float lit = spvDepthCast(set.shadow_map).sample_compare(set.shadow_sampler, at, 0.5);
    float expected = set.shadow_map.read(uint2(gl_FragCoord.xy), 0u).x >= 0.5 ? 1.0 : 0.0;
    out.out_var_SV_Target0 = float4(lit == expected ? lit : 0.5, 0.0, 0.0, 1.0);
    return out;
}
)";

constexpr const char *k_minified_fragment = R"(
#include <metal_stdlib>
using namespace metal;
struct spvDescriptorSetBuffer1
{
    texture2d<float> image [[id(100)]];
    sampler image_sampler [[id(200)]];
};
struct @_out
{
    float4 out_var_SV_Target0 [[color(0)]];
};
fragment @_out @(float4 gl_FragCoord [[position]], constant spvDescriptorSetBuffer1& set [[buffer(1)]])
{
    @_out out = {};
    float2 at = gl_FragCoord.xy * 0.0725;
    float4 chosen = set.image.sample(set.image_sampler, at);
    float4 first = set.image.sample(set.image_sampler, at, level(0.0));
    out.out_var_SV_Target0 = float4(all(chosen == first) ? 1.0 : 0.5, step(32.0, gl_FragCoord.x), 0.0, 1.0);
    return out;
}
)";

constexpr const char *k_infinite_fragment = R"(
#include <metal_stdlib>
using namespace metal;
struct @_out
{
    float4 out_var_SV_Target0 [[color(0)]];
};
fragment @_out @(float4 gl_FragCoord [[position]])
{
    @_out out = {};
    out.out_var_SV_Target0 = float4(as_type<float>(0x7f800000u + (uint(gl_FragCoord.x) & 1u)), 0.0, 0.0, 1.0);
    return out;
}
)";

constexpr const char *k_undrawable_fragment = R"(
#include <metal_stdlib>
using namespace metal;
fragment void @(constant uint* spvBufferSizeConstants [[buffer(25)]])
{
}
)";

constexpr uint32_t k_tolerated_units[k_format_count] = {4, 1, 4};
const Modes k_other_modes = {"relaxed", "relaxed-fast-functions", "fast"};
const Modes k_synthetic_modes = {"relaxed", "relaxed-fast-functions", "fast", "safe+exp2", "safe+fast"};

struct SyntheticResults {
    ModuleResult transcendental, exact, shadow, minified, infinite, undrawable;
};

void test_half_units_are_ordered()
{
    expect(half_units(0x3c00) == 0x3c00 && half_units(0xbc00) == -0x3c00, "one and minus one are opposite");
    expect(half_units(0x3c01) - half_units(0x3c00) == 1, "neighbours are one unit apart");
    expect(half_units(0x8000) == 0, "minus zero is zero");
}

void test_differences_are_counted()
{
    const Units reference = {0, 10, 20, 30, 1, 1, 1, 1, 5, 5, 5, 5};
    const Units other = {0, 10, 20, 30, 1, 2, 1, 6, 5, 5, 5, 99};
    Difference difference;
    add_difference(difference, reference, other, {false, false, true});
    expect(difference.pixels == 2 && difference.differing_pixels == 1, "excluded pixels are not compared");
    expect(difference.greatest[1] == 1 && difference.greatest[3] == 5, "the greatest difference of each channel");
    expect(difference.sum[1] == 1 && difference.sum[3] == 5, "the summed difference of each channel");
    const uint64_t(&buckets)[k_buckets] = difference.values_in_bucket;
    expect(buckets[0] == 6 && buckets[1] == 1 && buckets[2] == 0 && buckets[3] == 1, "values by difference");
}

void test_non_finite_pixels_are_counted_by_side()
{
    const int32_t infinite = k_half_infinity;
    const Units reference = {0, 0, 0, 0, infinite, 0, 0, 0, 0, 0, 0, infinite + 1, 0, 0, 0, 0};
    const Units other = {0, 0, -infinite, 0, 0, 0, 0, 0, 0, infinite, 0, 0, 0, 0, 0, 0};
    NonFinitePixels pixels;
    const std::vector<bool> excluded = add_non_finite(pixels, reference, other);
    expect(pixels.other_only == 1 && pixels.reference_only == 1 && pixels.both == 1, "each side of an asymmetry");
    expect(excluded == std::vector<bool>({true, true, true, false}), "a pixel with a non-finite side is excluded");
}

ModeResult mode_result(const std::string &failure, uint64_t repeat_differences)
{
    ModeResult result;
    result.mode = "fast";
    result.failure = failure;
    result.repeat_differences = repeat_differences;
    return result;
}

void test_a_failed_mode_is_reported_as_failed()
{
    const ModeResult failed = mode_result("no such function", 0), stable = mode_result("", 0);
    const ModeResult unstable = mode_result("", 7);
    expect(repeat_note(0xfeed, failed) == "fast: 000000000000feed: failed: no such function\n", "a failed mode says so");
    expect(repeat_note(0xfeed, stable).empty(), "a mode that draws the same picture twice has no line");
    expect(repeat_note(0xfeed, unstable) == "fast: 000000000000feed: 7 pixels differ between two draws\n",
           "a mode that does not says how many pixels differ");
    Results results(3);
    results[0].modes = {failed};
    results[1].modes = {stable};
    results[2].modes = {unstable};
    expect(mode_summary(results, 0) == "1 modules differ, 1 failed", "the summary counts failed modules apart");
}

void expect_repeats(const ModuleResult &result, const Modes &modes, const std::string &name)
{
    expect(result.failure.empty(), name + " is measured: " + result.failure);
    expect(result.modes.size() == modes.size(), name + " is measured in every mode");
    expect(result.reference_repeat_differences == 0, name + ": the reference drawn twice is one picture");
    for (const ModeResult &mode : result.modes) {
        expect(mode.failure.empty(), name + " compiles in " + mode.mode + ": " + mode.failure);
        expect(mode.repeat_differences == 0, name + ": " + mode.mode + " drawn twice is one picture");
    }
}

void expect_transcendental(const ModuleResult &result, const Modes &modes)
{
    expect_repeats(result, modes, "transcendental");
    bool is_moved = false;
    for (const ModeResult &mode : result.modes)
        for (uint32_t f = 0; f < k_format_count; f++) {
            const Difference &difference = mode.formats[f];
            const uint32_t units = greatest_units(difference);
            is_moved |= units != 0;
            expect(!result.is_flat[f], std::string("transcendental varies over ") + k_formats[f].name);
            expect(difference.pixels == 2ull * k_seeds * k_target_size * k_target_size, "every pixel is compared");
            expect(units <= k_tolerated_units[f], "transcendental, " + mode.mode + ", " + k_formats[f].name + ": " +
                                                      std::to_string(units) + " units, tolerated " +
                                                      std::to_string(k_tolerated_units[f]));
        }
    expect(is_moved, "a mode moves the transcendental picture (the comparison sees differences)");
}

void expect_exact(const ModuleResult &result, const Modes &modes)
{
    expect_repeats(result, modes, "exact");
    for (const ModeResult &mode : result.modes)
        for (uint32_t f = 0; f < k_format_count; f++) {
            expect(!result.is_flat[f], "the exact picture varies");
            expect(mode.formats[f].pixels != 0 && mode.formats[f].differing_pixels == 0,
                   "exact, " + mode.mode + ": no arithmetic, no difference");
        }
}

void expect_shadow(const ModuleResult &result, const Modes &modes)
{
    expect_repeats(result, modes, "shadow");
    expect(!result.is_flat[0], "the shadow picture varies");
    expect(result.unsaturated_values[0] == 0, "a depth texture is compared, less or equal");
}

void expect_minified(const ModuleResult &result, const Modes &modes)
{
    expect_repeats(result, modes, "minified");
    expect(!result.is_flat[0], "the minified picture varies");
    expect(result.unsaturated_values[0] == 0, "no derivative chooses a texture level");
}

void expect_infinite(const ModuleResult &result, const Modes &modes)
{
    expect_repeats(result, modes, "infinite");
    for (const ModeResult &mode : result.modes) {
        const uint64_t pixels = (uint64_t)k_seeds * k_target_size * k_target_size;
        expect(mode.non_finite.both == pixels, "infinite, " + mode.mode + ": every pixel is non-finite in both modes");
        expect(mode.formats[0].pixels == 0, "infinite, " + mode.mode + ": non-finite pixels are not compared");
    }
}

bool calls_exp2_power(MetalBackend *backend, uint64_t hash)
{
    return [pack_module_source(*backend, *pack_module(*backend, hash)) containsString:@"h3_powr("];
}

void expect_powers_follow_the_mode(uint64_t hash)
{
    expect(calls_exp2_power(make_backend("safe+exp2"), hash), "safe+exp2 compiles its powers as exp2");
    expect(calls_exp2_power(make_backend("safe"), hash), "a mode that names no power compiles them as exp2 too");
    expect(!calls_exp2_power(make_backend("safe+precise"), hash), "safe+precise keeps the translated power");
    setenv("HALO3_METAL_POWER", "quick", 1);
    MetalBackend *backend = new MetalBackend{};
    backend->device = g_device;
    expect(pstate(*backend).power == metal_power_function("exp2"), "an unknown power function means exp2");
    expect(calls_exp2_power(backend, hash), "and compiles the powers as exp2");
}

SyntheticResults measure_synthetic_pack(const std::string &work, const Modes &modes)
{
    SyntheticPack synthetic;
    for (const char *source :
         {k_transcendental_fragment, k_exact_fragment, k_shadow_fragment, k_minified_fragment, k_infinite_fragment,
          k_undrawable_fragment})
        synthetic.add_module(k_model_fragment, source);
    const std::string archive = work + "/synthetic.msl.pack";
    expect(write_file(archive, synthetic.msl_archive()), "the archive is written");
    setenv("HALO3_METAL_MSL_ARCHIVE", archive.c_str(), 1);
    const Bytes file = synthetic.version_2();
    s_shader_pack *pack = shader_pack_open_memory(file.data(), file.size());
    if (!expect(pack != nullptr, std::string("the pack opens: ") + shader_pack_last_error()))
        return {};
    const std::vector<ModuleResult> results = measure_pack(pack, modes);
    shader_pack_close(pack);
    if (!expect(results.size() == 6, std::to_string(results.size()) + " pixel modules found, expected 6"))
        return {};
    print_report(results, modes);
    return {results[0], results[1], results[2], results[3], results[4], results[5]};
}

Modes with_synthetic_modes(const Modes &asked)
{
    Modes modes = k_synthetic_modes;
    for (const std::string &mode : asked)
        if (std::find(modes.begin(), modes.end(), mode) == modes.end())
            modes.push_back(mode);
    return modes;
}

bool are_known(const Modes &modes)
{
    for (const std::string &mode : modes) {
        const ModeName name = mode_name(mode);
        if (metal_math_mode(name.math.c_str()) != nullptr && metal_power_function(name.power.c_str()) != nullptr)
            continue;
        printf("%s is not a math mode, or a math mode, %c and a power function\n", mode.c_str(), k_power_separator);
        return false;
    }
    return true;
}

int run_tests(const std::string &work, const Modes &asked)
{
    if (!are_known(asked))
        return 1;
    const Modes modes = with_synthetic_modes(asked);
    test_half_units_are_ordered();
    test_differences_are_counted();
    test_non_finite_pixels_are_counted_by_side();
    test_a_failed_mode_is_reported_as_failed();
    const SyntheticResults results = measure_synthetic_pack(work, modes);
    expect_transcendental(results.transcendental, modes);
    expect_powers_follow_the_mode(results.transcendental.hash);
    expect_exact(results.exact, modes);
    expect_shadow(results.shadow, modes);
    expect_minified(results.minified, modes);
    expect_infinite(results.infinite, modes);
    expect(!results.undrawable.failure.empty(), "a module the game cannot draw is reported, not measured");
    printf("%u checks, %u failures\n", g_checks, g_failures);
    return g_failures == 0 ? 0 : 1;
}

int measure_archive(int count, char **names)
{
    s_shader_pack *pack = shader_pack_open(names[0]);
    if (pack == nullptr) {
        printf("%s: %s\n", names[0], shader_pack_last_error());
        return 1;
    }
    const Modes modes = count > 1 ? Modes(names + 1, names + count) : k_other_modes;
    if (!are_known(modes))
        return 1;
    const Results results = measure_pack(pack, modes);
    print_report(results, modes);
    for (size_t mode = 0; mode < modes.size(); mode++) {
        const uint32_t failed = failed_modules(results, mode);
        expect(failed == 0, modes[mode] + " fails for " + std::to_string(failed) + " modules");
    }
    shader_pack_close(pack);
    return g_failures == 0 ? 0 : 1;
}

}

int main(int argc, char **argv)
{
    @autoreleasepool {
        g_device = MTLCreateSystemDefaultDevice();
        g_queue = [g_device newCommandQueue];
        if (argc >= 3 && strcmp(argv[1], "test") == 0)
            return run_tests(argv[2], Modes(argv + 3, argv + argc));
        if (argc >= 3 && strcmp(argv[1], "measure") == 0)
            return measure_archive(argc - 2, argv + 2);
        printf("usage: pack_math_image_test test <work directory> [mode...] | measure <version 2 pack> [mode...]\n");
        return 2;
    }
}
