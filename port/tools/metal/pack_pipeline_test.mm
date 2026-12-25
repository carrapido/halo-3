#import <Foundation/Foundation.h>
#import <Metal/Metal.h>

#include <math.h>
#include <stdio.h>
#include <string.h>
#include <string>
#include <vector>

#include "../../sdk/d3d/metal_pack_bind.h"
#include "../../sdk/d3d/metal_pack_pipeline.h"
#include "pack_test_support.h"

struct Declaration {
    id<MTLResource> resource;
    MTLResourceUsage usage;
    MTLRenderStages stages;
};

struct Arguments {
    const char *setter;
    NSUInteger bytes, index;
};

@interface RecordingEncoder : NSObject {
  @public
    std::vector<Declaration> declarations;
    std::vector<Arguments> arguments;
}
@end

@implementation RecordingEncoder

- (void)useResource:(id<MTLResource>)resource usage:(MTLResourceUsage)usage stages:(MTLRenderStages)stages
{
    declarations.push_back({resource, usage, stages});
}

- (void)useResource:(id<MTLResource>)resource usage:(MTLResourceUsage)usage
{
    declarations.push_back({resource, usage, 0});
}

- (void)setVertexBytes:(const void *)bytes length:(NSUInteger)length atIndex:(NSUInteger)index
{
    arguments.push_back({"vertex", bytes != nullptr ? length : 0, index});
}

- (void)setFragmentBytes:(const void *)bytes length:(NSUInteger)length atIndex:(NSUInteger)index
{
    arguments.push_back({"fragment", bytes != nullptr ? length : 0, index});
}

- (void)setBytes:(const void *)bytes length:(NSUInteger)length atIndex:(NSUInteger)index
{
    arguments.push_back({"kernel", bytes != nullptr ? length : 0, index});
}

@end

namespace {

constexpr uint32_t k_targets = 2, k_width = 2;
constexpr uint32_t k_position_buffer = 2, k_null_buffer = 17;
constexpr uint32_t k_no_color_outputs = 0;
constexpr float k_tolerance = 0.01f;
constexpr uint32_t k_alpha_enabled = 0x80, k_alpha_greater = 5;

constexpr Color k_clear_color[k_targets] = {{5, 6, 7, 8}, {9, 10, 11, 12}};

struct Picture {
    Color pixel[k_targets][k_width];
};

struct Pipeline {
    id<MTLRenderPipelineState> state;
    MetalPackLayout vertex, fragment;
};

using Recorder = void (^)(id<MTLRenderCommandEncoder>);

std::string text_of(Color c)
{
    char text[96];
    snprintf(text, sizeof(text), "(%g, %g, %g, %g)", c.r, c.g, c.b, c.a);
    return text;
}

bool is_near(float a, float b) { return fabsf(a - b) <= k_tolerance; }

void expect_color(Color actual, Color wanted, const std::string &what)
{
    const bool same = is_near(actual.r, wanted.r) && is_near(actual.g, wanted.g) && is_near(actual.b, wanted.b) &&
                      is_near(actual.a, wanted.a);
    expect(same, what + " is " + text_of(actual) + ", expected " + text_of(wanted));
}

MTLRenderPipelineDescriptor *make_descriptor(id<MTLFunction> vertex, id<MTLFunction> fragment)
{
    MTLRenderPipelineDescriptor *descriptor = [MTLRenderPipelineDescriptor new];
    descriptor.vertexFunction = vertex;
    descriptor.fragmentFunction = fragment;
    for (uint32_t i = 0; i < k_targets; i++)
        descriptor.colorAttachments[i].pixelFormat = MTLPixelFormatRGBA16Float;
    return descriptor;
}

Pipeline make_pipeline(MTLRenderPipelineDescriptor *descriptor)
{
    Pipeline pipeline;
    NSError *error = nil;
    MTLRenderPipelineReflection *reflection = nil;
    pipeline.state =
        [g_device newRenderPipelineStateWithDescriptor:descriptor
                                               options:MTLPipelineOptionBindingInfo | MTLPipelineOptionBufferTypeInfo
                                            reflection:&reflection
                                                 error:&error];
    if (!expect(pipeline.state != nil, "pipeline: " + message_of(error)))
        return pipeline;
    pipeline.vertex = metal_pack_layout(reflection.vertexBindings, k_metal_pack_vertex_arguments);
    pipeline.fragment = metal_pack_layout(reflection.fragmentBindings, k_metal_pack_fragment_arguments);
    return pipeline;
}

Pipeline full_screen_pipeline(NSString *fragment_source, NSString *name)
{
    return make_pipeline(
        make_descriptor(make_function(k_full_screen, @"full_screen"), make_function(fragment_source, name)));
}

id<MTLTexture> make_shared_texture(MTLPixelFormat format, uint32_t width, MTLTextureUsage usage)
{
    MTLTextureDescriptor *descriptor = [MTLTextureDescriptor new];
    descriptor.pixelFormat = format;
    descriptor.width = width;
    descriptor.usage = usage;
    descriptor.storageMode = MTLStorageModeShared;
    return [g_device newTextureWithDescriptor:descriptor];
}

id<MTLTexture> make_target()
{
    return make_shared_texture(MTLPixelFormatRGBA16Float, k_width, MTLTextureUsageRenderTarget);
}

void read_target(id<MTLTexture> target, Color (&pixels)[k_width])
{
    _Float16 texels[k_width][4];
    [target getBytes:texels bytesPerRow:sizeof(texels) fromRegion:MTLRegionMake2D(0, 0, k_width, 1) mipmapLevel:0];
    for (uint32_t x = 0; x < k_width; x++)
        pixels[x] = {texels[x][0], texels[x][1], texels[x][2], texels[x][3]};
}

void finish(id<MTLCommandBuffer> commands)
{
    [commands commit];
    [commands waitUntilCompleted];
    expect(commands.error == nil, "command buffer: " + message_of(commands.error));
}

Picture render(id<MTLRenderPipelineState> state, Recorder record)
{
    MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor renderPassDescriptor];
    for (uint32_t i = 0; i < k_targets; i++) {
        const Color clear = k_clear_color[i];
        pass.colorAttachments[i].texture = make_target();
        pass.colorAttachments[i].loadAction = MTLLoadActionClear;
        pass.colorAttachments[i].storeAction = MTLStoreActionStore;
        pass.colorAttachments[i].clearColor = MTLClearColorMake(clear.r, clear.g, clear.b, clear.a);
    }
    id<MTLCommandBuffer> commands = [g_queue commandBuffer];
    id<MTLRenderCommandEncoder> encoder = [commands renderCommandEncoderWithDescriptor:pass];
    [encoder setRenderPipelineState:state];
    record(encoder);
    [encoder endEncoding];
    finish(commands);
    Picture picture;
    for (uint32_t i = 0; i < k_targets; i++)
        read_target(pass.colorAttachments[i].texture, picture.pixel[i]);
    return picture;
}

void draw_triangle(id<MTLRenderCommandEncoder> encoder)
{
    [encoder drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
}

void draw_pixel(id<MTLRenderCommandEncoder> encoder, uint32_t x)
{
    [encoder setScissorRect:MTLScissorRect{x, 0, 1, 1}];
    draw_triangle(encoder);
}

Picture draw_plain(const Pipeline &pipeline)
{
    return render(pipeline.state, ^(id<MTLRenderCommandEncoder> encoder) { draw_triangle(encoder); });
}

id<MTLBuffer> make_buffer(const void *bytes, size_t size)
{
    return [g_device newBufferWithBytes:bytes length:size options:MTLResourceStorageModeShared];
}

id<MTLBuffer> make_color_buffer(Color color) { return make_buffer(&color, sizeof(color)); }

id<MTLTexture> make_texture(float value)
{
    id<MTLTexture> texture = make_shared_texture(MTLPixelFormatR32Float, 1, MTLTextureUsageShaderRead);
    [texture replaceRegion:MTLRegionMake2D(0, 0, 1, 1) mipmapLevel:0 withBytes:&value bytesPerRow:sizeof(value)];
    return texture;
}

id<MTLSamplerState> make_white_border_sampler()
{
    MTLSamplerDescriptor *descriptor = [MTLSamplerDescriptor new];
    descriptor.sAddressMode = descriptor.tAddressMode = MTLSamplerAddressModeClampToBorderColor;
    descriptor.borderColor = MTLSamplerBorderColorOpaqueWhite;
    descriptor.supportArgumentBuffers = YES;
    return [g_device newSamplerStateWithDescriptor:descriptor];
}

bool write_buffer(MetalPackGroup &group, uint32_t slot, id<MTLBuffer> buffer)
{
    return metal_pack_group_write(group, slot, buffer.gpuAddress, buffer);
}

bool write_texture(MetalPackGroup &group, uint32_t slot, id<MTLTexture> texture)
{
    return metal_pack_group_write(group, slot, texture.gpuResourceID._impl, texture);
}

bool write_sampler(MetalPackGroup &group, uint32_t slot, id<MTLSamplerState> sampler)
{
    return metal_pack_group_write(group, slot, sampler.gpuResourceID._impl, nil);
}

const MetalPackMember *member_of(const MetalPackLayout &layout, uint32_t slot)
{
    for (const MetalPackMember &member : layout.members)
        if (member.slot == slot)
            return &member;
    return nullptr;
}

NSString *const k_mixed_fragment = @R"(
struct mixed_arguments
{
    constant float4* tint [[id(0)]];
    constant float4* blocks [[id(10)]][2];
    array<texture2d<float>, 3> layers [[id(100)]];
    const device float4* table [[id(104)]];
    sampler border [[id(200)]];
    device float4* written [[id(300)]];
};
struct mixed_out
{
    float4 buffers [[color(0)]];
    float4 images [[color(1)]];
};
fragment mixed_out mixed(constant mixed_arguments& set [[buffer(1)]])
{
    set.written[0] = set.tint[0] * 2.0;
    mixed_out out = {};
    out.buffers = float4(set.tint[0].x, set.blocks[0][0].x, set.blocks[1][0].x, set.table[0].y);
    out.images = float4(set.layers[0].read(uint2(0)).x, set.layers[1].read(uint2(0)).x, set.layers[2].read(uint2(0)).x,
                        set.layers[0].sample(set.border, float2(5.0)).x);
    return out;
}
)";

void test_mixed_argument_buffer()
{
    const Pipeline pipeline = full_screen_pipeline(k_mixed_fragment, @"mixed");
    if (pipeline.state == nil)
        return;
    expect(pipeline.fragment.members.size() == 9, "array members are expanded: 9 members");
    for (const uint32_t slot : {0u, 10u, 11u, 100u, 101u, 102u, 104u, 200u, 300u}) {
        const MetalPackMember *member = member_of(pipeline.fragment, slot);
        if (expect(member != nullptr, "slot " + std::to_string(slot) + " is a member"))
            expect(member->is_written == (slot == 300), "slot " + std::to_string(slot) + " write access");
    }

    id<MTLBuffer> tint = make_color_buffer({2, 3, 4, 5}), written = make_color_buffer({});
    id<MTLBuffer> blocks[2] = {make_color_buffer({16, 0, 0, 0}), make_color_buffer({32, 0, 0, 0})};
    id<MTLBuffer> table = make_color_buffer({0, 64, 0, 0});
    id<MTLTexture> layers[3] = {make_texture(6), make_texture(7), make_texture(8)};
    id<MTLSamplerState> border = make_white_border_sampler();
    MetalPackGroup group;
    metal_pack_group_reset(group);
    bool is_written = write_buffer(group, 0, tint) && write_buffer(group, 104, table) &&
                      write_buffer(group, 300, written) && write_sampler(group, 200, border);
    for (uint32_t i = 0; i < 2; i++)
        is_written = is_written && write_buffer(group, 10 + i, blocks[i]);
    for (uint32_t i = 0; i < 3; i++)
        is_written = is_written && write_texture(group, 100 + i, layers[i]);
    if (!expect(is_written, "the group takes every binding"))
        return;

    MetalPackGroup *bound = &group;
    const Picture picture = render(pipeline.state, ^(id<MTLRenderCommandEncoder> encoder) {
        MetalPackResidency residency;
        metal_pack_begin_encoder(residency);
        if (expect(metal_pack_bind_fragment(encoder, residency, pipeline.fragment, *bound), "the fragment stage binds"))
            draw_triangle(encoder);
    });
    expect_color(picture.pixel[0][0], {2, 16, 32, 64}, "constant and storage buffers");
    expect_color(picture.pixel[1][0], {6, 7, 8, 1}, "texture array and sampler");
    expect_color(*(const Color *)written.contents, {4, 6, 8, 10}, "the written storage buffer");
}

NSString *const k_two_stage_vertex = @R"(
struct two_stage_vertex_arguments
{
    constant float4* tint [[id(4)]];
    texture2d<float> height [[id(101)]];
};
struct two_stage_vertex_out
{
    float4 tint [[user(locn0)]];
    float4 position [[position]];
};
vertex two_stage_vertex_out two_stage_vertex(constant two_stage_vertex_arguments& set [[buffer(0)]],
                                             uint index [[vertex_id]])
{
    two_stage_vertex_out out = {};
    out.tint = float4(set.tint[0].xyz, set.height.read(uint2(0)).x);
    out.position = float4(float2((index << 1) & 2, index & 2) * 2.0 - 1.0, 0.0, 1.0);
    return out;
}
)";

NSString *const k_two_stage_fragment = @R"(
struct two_stage_fragment_arguments
{
    texture2d<float> image [[id(100)]];
    texture2d<float> mask [[id(101)]];
    sampler border [[id(200)]];
};
struct two_stage_fragment_in
{
    float4 tint [[user(locn0)]];
};
struct two_stage_fragment_out
{
    float4 tint [[color(0)]];
    float4 images [[color(1)]];
};
fragment two_stage_fragment_out two_stage_fragment(two_stage_fragment_in in [[stage_in]],
                                                   constant two_stage_fragment_arguments& set [[buffer(1)]])
{
    two_stage_fragment_out out = {};
    out.tint = in.tint;
    out.images = float4(set.image.read(uint2(0)).x, set.mask.read(uint2(0)).x,
                        set.image.sample(set.border, float2(5.0)).x, 3.0);
    return out;
}
)";

void test_stages_with_different_layouts()
{
    const Pipeline pipeline =
        make_pipeline(make_descriptor(make_function(k_two_stage_vertex, @"two_stage_vertex"),
                                      make_function(k_two_stage_fragment, @"two_stage_fragment")));
    if (pipeline.state == nil)
        return;
    id<MTLBuffer> tint = make_color_buffer({2, 3, 4, 0});
    id<MTLTexture> height = make_texture(21), image = make_texture(22), mask = make_texture(23);
    id<MTLSamplerState> border = make_white_border_sampler();
    MetalPackGroup vertex_group, fragment_group;
    metal_pack_group_reset(vertex_group);
    metal_pack_group_reset(fragment_group);
    const bool is_written = write_buffer(vertex_group, 4, tint) && write_texture(vertex_group, 101, height) &&
                            write_texture(fragment_group, 100, image) && write_texture(fragment_group, 101, mask) &&
                            write_sampler(fragment_group, 200, border);
    if (!expect(is_written, "both groups take their bindings"))
        return;

    MetalPackGroup *vertex_bound = &vertex_group, *fragment_bound = &fragment_group;
    const Picture picture = render(pipeline.state, ^(id<MTLRenderCommandEncoder> encoder) {
        MetalPackResidency residency;
        metal_pack_begin_encoder(residency);
        const bool is_bound = metal_pack_bind_vertex(encoder, residency, pipeline.vertex, *vertex_bound) &&
                              metal_pack_bind_fragment(encoder, residency, pipeline.fragment, *fragment_bound);
        if (expect(is_bound, "both stages bind"))
            draw_triangle(encoder);
    });
    expect_color(picture.pixel[0][0], {2, 3, 4, 21}, "the vertex stage's bindings");
    expect_color(picture.pixel[1][0], {22, 23, 1, 3}, "the fragment stage's bindings");
}

NSString *const k_unbound_fragment = @R"(
struct unbound_arguments
{
    constant float4* tint [[id(0)]];
    texture2d<float> bound [[id(100)]];
    texture2d<float> unbound [[id(101)]];
};
fragment float4 unbound(constant unbound_arguments& set [[buffer(1)]])
{
    return float4(set.tint[0].x, set.bound.read(uint2(0)).x, is_null_texture(set.unbound) ? 30.0 : 40.0,
                  is_null_texture(set.bound) ? 30.0 : 40.0);
}
)";

void test_unbound_binding()
{
    const Pipeline pipeline = full_screen_pipeline(k_unbound_fragment, @"unbound");
    if (pipeline.state == nil)
        return;
    id<MTLBuffer> tint = make_color_buffer({2, 0, 0, 0});
    id<MTLTexture> image = make_texture(22), previous = make_texture(23);
    MetalPackGroup group;
    metal_pack_group_reset(group);
    write_texture(group, 101, previous);
    metal_pack_group_reset(group);
    if (!expect(write_buffer(group, 0, tint) && write_texture(group, 100, image), "the group takes its bindings"))
        return;

    const MetalPackArguments arguments = metal_pack_arguments(pipeline.fragment, group);
    const uint64_t wanted[3] = {tint.gpuAddress, image.gpuResourceID._impl, 0};
    if (expect(arguments.bytes == sizeof(wanted), "the argument buffer holds three members"))
        expect(memcmp(arguments.data, wanted, sizeof(wanted)) == 0, "the unbound member is zero, the others are set");

    MetalPackGroup *bound = &group;
    const Picture picture = render(pipeline.state, ^(id<MTLRenderCommandEncoder> encoder) {
        MetalPackResidency residency;
        metal_pack_begin_encoder(residency);
        if (expect(metal_pack_bind_fragment(encoder, residency, pipeline.fragment, *bound), "the fragment stage binds"))
            draw_triangle(encoder);
    });
    expect_color(picture.pixel[0][0], {2, 22, 30, 40}, "a null texture for the unbound binding");
}

void test_group_limits()
{
    id<MTLBuffer> buffer = make_color_buffer({});
    MetalPackGroup group;
    metal_pack_group_reset(group);
    expect(write_buffer(group, k_metal_pack_slots - 1, buffer), "the last slot is accepted");
    expect(!write_buffer(group, k_metal_pack_slots, buffer), "a slot past the last is refused");
    metal_pack_group_reset(group);
    bool is_written = true;
    for (uint32_t slot = 0; slot < k_metal_pack_max_bindings; slot++)
        is_written = write_buffer(group, slot, buffer) && is_written;
    expect(is_written, "a group holds its maximum number of bindings");
    expect(!write_buffer(group, k_metal_pack_max_bindings, buffer), "a binding past the maximum is refused");
    expect(write_buffer(group, 0, buffer), "a bound slot can still be rewritten in a full group");
}

NSString *const k_rewritten_fragment = @R"(
struct rewritten_arguments
{
    constant float4* tint [[id(0)]];
    texture2d<float> image [[id(100)]];
};
fragment float4 rewritten(constant rewritten_arguments& set [[buffer(1)]])
{
    return float4(set.tint[0].xyz, set.image.read(uint2(0)).x);
}
)";

void test_group_rewritten_between_draws()
{
    const Pipeline pipeline = full_screen_pipeline(k_rewritten_fragment, @"rewritten");
    if (pipeline.state == nil)
        return;
    id<MTLBuffer> tints[2] = {make_color_buffer({1, 2, 3, 0}), make_color_buffer({11, 12, 13, 0})};
    id<MTLTexture> images[2] = {make_texture(4), make_texture(14)};
    id<MTLBuffer> __strong *tint = tints;
    id<MTLTexture> __strong *image = images;
    const Picture picture = render(pipeline.state, ^(id<MTLRenderCommandEncoder> encoder) {
        MetalPackResidency residency;
        metal_pack_begin_encoder(residency);
        MetalPackGroup group;
        metal_pack_group_reset(group);
        for (uint32_t draw = 0; draw < 2; draw++) {
            const bool is_written = write_buffer(group, 0, tint[draw]) && write_texture(group, 100, image[draw]);
            if (expect(is_written && metal_pack_bind_fragment(encoder, residency, pipeline.fragment, group),
                       "draw " + std::to_string(draw) + " binds"))
                draw_pixel(encoder, draw);
        }
        metal_pack_group_reset(group);
    });
    expect_color(picture.pixel[0][0], {1, 2, 3, 4}, "the first draw");
    expect_color(picture.pixel[0][1], {11, 12, 13, 14}, "the second draw");
}

void test_residency_is_declared_once_per_encoder()
{
    id<MTLBuffer> buffer = make_color_buffer({}), other = make_color_buffer({});
    const uint32_t both_stages = k_metal_pack_use_vertex | k_metal_pack_use_fragment;
    MetalPackResidency residency;
    metal_pack_begin_encoder(residency);
    expect(metal_pack_missing_uses(residency, buffer, k_metal_pack_use_vertex) == k_metal_pack_use_vertex,
           "a first use is declared");
    expect(metal_pack_missing_uses(residency, buffer, k_metal_pack_use_vertex) == 0, "a repeated use is not");
    expect(metal_pack_missing_uses(residency, buffer, k_metal_pack_use_fragment) == both_stages,
           "a use by another stage is declared with the uses before it");
    expect(metal_pack_missing_uses(residency, buffer, k_metal_pack_use_fragment | k_metal_pack_use_write) ==
               (both_stages | k_metal_pack_use_write),
           "a first write is declared");
    expect(metal_pack_missing_uses(residency, buffer, both_stages) == 0, "a read after the write is not");
    expect(metal_pack_missing_uses(residency, other, k_metal_pack_use_vertex) == k_metal_pack_use_vertex,
           "resources are tracked apart");
    metal_pack_begin_encoder(residency);
    expect(metal_pack_missing_uses(residency, buffer, k_metal_pack_use_vertex) == k_metal_pack_use_vertex,
           "a new encoder declares its uses again");
}

MetalPackLayout layout_of(std::vector<MetalPackMember> members)
{
    MetalPackLayout layout;
    layout.bytes = (uint32_t)members.size() * 8;
    layout.members = std::move(members);
    return layout;
}

void expect_declarations(RecordingEncoder *recorder, const std::vector<Declaration> &wanted, const std::string &what)
{
    const std::vector<Declaration> &actual = recorder->declarations;
    if (!expect(actual.size() == wanted.size(), what + ": " + std::to_string(actual.size()) + " declarations, expected " +
                                                    std::to_string(wanted.size())))
        return;
    for (size_t i = 0; i < wanted.size(); i++) {
        const std::string which = what + ": declaration " + std::to_string(i);
        expect(actual[i].resource == wanted[i].resource, which + " names the bound resource");
        expect(actual[i].usage == wanted[i].usage, which + " has usage " + std::to_string(wanted[i].usage));
        expect(actual[i].stages == wanted[i].stages, which + " has stages " + std::to_string(wanted[i].stages));
    }
}

void expect_arguments(RecordingEncoder *recorder, const Arguments &wanted)
{
    const std::string what = std::string("the ") + wanted.setter + " stage's arguments";
    if (!expect(recorder->arguments.size() == 1, what + " are set once"))
        return;
    const Arguments &actual = recorder->arguments.front();
    expect(strcmp(actual.setter, wanted.setter) == 0, what + " go through its own setter, not " + actual.setter);
    expect(actual.bytes == wanted.bytes && actual.index == wanted.index,
           what + " are " + std::to_string(wanted.bytes) + " bytes at buffer " + std::to_string(wanted.index));
}

void test_render_residency_declarations()
{
    id<MTLBuffer> read = make_color_buffer({}), written = make_color_buffer({});
    id<MTLTexture> image = make_texture(1);
    const MetalPackLayout layout = layout_of({{0, 0, false}, {100, 8, false}, {200, 16, false}, {300, 24, true}});
    MetalPackGroup group;
    metal_pack_group_reset(group);
    const bool is_written = write_buffer(group, 0, read) && write_texture(group, 100, image) &&
                            write_sampler(group, 200, make_white_border_sampler()) && write_buffer(group, 300, written);
    if (!expect(is_written, "the group takes every binding"))
        return;
    const MTLResourceUsage reads = MTLResourceUsageRead, writes = MTLResourceUsageRead | MTLResourceUsageWrite;

    RecordingEncoder *fragment = [RecordingEncoder new];
    MetalPackResidency residency;
    metal_pack_begin_encoder(residency);
    metal_pack_bind_fragment((id<MTLRenderCommandEncoder>)fragment, residency, layout, group);
    expect_declarations(fragment,
                        {{read, reads, MTLRenderStageFragment},
                         {image, reads, MTLRenderStageFragment},
                         {written, writes, MTLRenderStageFragment}},
                        "a fragment stage");
    expect_arguments(fragment, {"fragment", layout.bytes, k_metal_pack_fragment_arguments});

    RecordingEncoder *vertex = [RecordingEncoder new];
    metal_pack_begin_encoder(residency);
    metal_pack_bind_vertex((id<MTLRenderCommandEncoder>)vertex, residency, layout, group);
    expect_declarations(vertex,
                        {{read, reads, MTLRenderStageVertex},
                         {image, reads, MTLRenderStageVertex},
                         {written, writes, MTLRenderStageVertex}},
                        "a vertex stage");
    expect_arguments(vertex, {"vertex", layout.bytes, k_metal_pack_vertex_arguments});
}

void test_one_declaration_per_encoder()
{
    id<MTLBuffer> buffer = make_color_buffer({});
    const MetalPackLayout layout = layout_of({{0, 0, false}});
    MetalPackGroup group;
    metal_pack_group_reset(group);
    if (!expect(write_buffer(group, 0, buffer), "the group takes the buffer"))
        return;
    const MTLRenderStages both_stages = MTLRenderStageVertex | MTLRenderStageFragment;

    RecordingEncoder *recorder = [RecordingEncoder new];
    id<MTLRenderCommandEncoder> encoder = (id<MTLRenderCommandEncoder>)recorder;
    MetalPackResidency residency;
    metal_pack_begin_encoder(residency);
    metal_pack_bind_fragment(encoder, residency, layout, group);
    metal_pack_bind_fragment(encoder, residency, layout, group);
    expect_declarations(recorder, {{buffer, MTLResourceUsageRead, MTLRenderStageFragment}}, "two binds in one encoder");
    metal_pack_bind_vertex(encoder, residency, layout, group);
    expect_declarations(recorder,
                        {{buffer, MTLResourceUsageRead, MTLRenderStageFragment},
                         {buffer, MTLResourceUsageRead, both_stages}},
                        "the other stage in the same encoder");

    RecordingEncoder *next = [RecordingEncoder new];
    metal_pack_begin_encoder(residency);
    metal_pack_bind_fragment((id<MTLRenderCommandEncoder>)next, residency, layout, group);
    expect_declarations(next, {{buffer, MTLResourceUsageRead, MTLRenderStageFragment}}, "the next encoder");
}

void test_kernel_residency_declarations()
{
    id<MTLBuffer> read = make_color_buffer({}), written = make_color_buffer({});
    const MetalPackLayout layout = layout_of({{0, 0, false}, {300, 8, true}});
    MetalPackGroup group;
    metal_pack_group_reset(group);
    if (!expect(write_buffer(group, 0, read) && write_buffer(group, 300, written), "the group takes both buffers"))
        return;
    RecordingEncoder *recorder = [RecordingEncoder new];
    id<MTLComputeCommandEncoder> encoder = (id<MTLComputeCommandEncoder>)recorder;
    MetalPackResidency residency;
    metal_pack_begin_encoder(residency);
    metal_pack_bind_kernel(encoder, residency, layout, group);
    expect_arguments(recorder, {"kernel", layout.bytes, k_metal_pack_vertex_arguments});
    metal_pack_bind_kernel(encoder, residency, layout_of({{300, 0, true}}), group);
    expect_declarations(recorder,
                        {{read, MTLResourceUsageRead, 0}, {written, MTLResourceUsageRead | MTLResourceUsageWrite, 0}},
                        "a kernel bound twice");
}

void test_layout_fit()
{
    MetalPackLayout layout;
    layout.bytes = k_metal_pack_max_argument_bytes;
    expect(metal_pack_layout_fits(layout), "a layout as large as the argument buffer fits");
    layout.bytes += 8;
    expect(!metal_pack_layout_fits(layout), "a layout one member larger does not");
}

NSString *const k_null_input_vertex = @R"(
struct null_input_vertex_in
{
    float2 position [[attribute(0)]];
    float4 missing_float [[attribute(1)]];
    int4 missing_integer [[attribute(2)]];
};
struct null_input_vertex_out
{
    float4 missing_float [[user(locn0)]];
    float4 missing_integer [[user(locn1)]];
    float4 position [[position]];
};
vertex null_input_vertex_out null_input_vertex(null_input_vertex_in in [[stage_in]])
{
    null_input_vertex_out out = {};
    out.missing_float = in.missing_float + 2.0;
    out.missing_integer = float4(in.missing_integer) + 7.0;
    out.position = float4(in.position, 0.0, 1.0);
    return out;
}
)";

NSString *const k_null_input_fragment = @R"(
struct null_input_fragment_in
{
    float4 missing_float [[user(locn0)]];
    float4 missing_integer [[user(locn1)]];
};
struct null_input_fragment_out
{
    float4 missing_float [[color(0)]];
    float4 missing_integer [[color(1)]];
};
fragment null_input_fragment_out null_input_fragment(null_input_fragment_in in [[stage_in]])
{
    null_input_fragment_out out = {};
    out.missing_float = in.missing_float;
    out.missing_integer = in.missing_integer;
    return out;
}
)";

void set_attribute(MTLVertexDescriptor *descriptor, uint32_t index, MTLVertexFormat format, uint32_t buffer,
                   uint32_t offset)
{
    descriptor.attributes[index].format = format;
    descriptor.attributes[index].bufferIndex = buffer;
    descriptor.attributes[index].offset = offset;
}

MTLVertexDescriptor *null_input_vertex_descriptor()
{
    MTLVertexDescriptor *descriptor = [MTLVertexDescriptor vertexDescriptor];
    set_attribute(descriptor, 0, MTLVertexFormatFloat2, k_position_buffer, 0);
    set_attribute(descriptor, 1, MTLVertexFormatFloat4, k_null_buffer, XENOS_VERTEX_NULL_FLOAT_OFFSET);
    set_attribute(descriptor, 2, MTLVertexFormatInt4, k_null_buffer, XENOS_VERTEX_NULL_INTEGER_OFFSET);
    descriptor.layouts[k_position_buffer].stride = 2 * sizeof(float);
    descriptor.layouts[k_null_buffer].stride = XENOS_VERTEX_NULL_BUFFER_SIZE;
    descriptor.layouts[k_null_buffer].stepFunction = MTLVertexStepFunctionConstant;
    descriptor.layouts[k_null_buffer].stepRate = 0;
    return descriptor;
}

void test_null_vertex_buffer()
{
    MTLRenderPipelineDescriptor *descriptor =
        make_descriptor(make_function(k_null_input_vertex, @"null_input_vertex"),
                        make_function(k_null_input_fragment, @"null_input_fragment"));
    descriptor.vertexDescriptor = null_input_vertex_descriptor();
    const Pipeline pipeline = make_pipeline(descriptor);
    if (pipeline.state == nil)
        return;
    const float corners[6] = {-1, -1, 3, -1, -1, 3}, stale[8] = {90, 91, 92, 93, 94, 95, 96, 97};
    id<MTLBuffer> positions = make_buffer(corners, sizeof(corners)), previous = make_buffer(stale, sizeof(stale));
    const Picture picture = render(pipeline.state, ^(id<MTLRenderCommandEncoder> encoder) {
        [encoder setVertexBuffer:positions offset:0 atIndex:k_position_buffer];
        [encoder setVertexBuffer:previous offset:0 atIndex:k_null_buffer];
        metal_pack_bind_null_vertex_buffer(encoder, k_null_buffer);
        draw_triangle(encoder);
    });
    expect_color(picture.pixel[0][0], {2, 2, 2, 3}, "a missing float input (0, 0, 0, 1) plus 2");
    expect_color(picture.pixel[1][0], {7, 7, 7, 7}, "a missing integer input (0, 0, 0, 0) plus 7");
}

NSString *const k_constants_fragment = @R"(
constant bool alpha_enable [[function_constant(0)]];
constant uint alpha_control [[function_constant(32310)]];
constant float scale_0 [[function_constant(32304)]];
constant float scale_1 [[function_constant(32305)]];
constant float offset_x [[function_constant(32308)]];
constant float offset_y [[function_constant(32309)]];
struct constants_out
{
    float4 alpha [[color(0)]];
    float4 patches [[color(1)]];
};
fragment constants_out constants()
{
    const float alpha = 0.25;
    if (alpha_enable && alpha <= float(alpha_control >> 8) / 255.0)
        discard_fragment();
    constants_out out = {};
    out.alpha = float4(alpha_enable ? 1.0 : 2.0, float(alpha_control & 0xffu), float(alpha_control >> 8), alpha);
    out.patches = float4(scale_0, scale_1, offset_x, offset_y);
    return out;
}
)";

s_gpu_graphics_state alpha_state(uint32_t flags, uint32_t reference)
{
    s_gpu_graphics_state state = {};
    const uint32_t control = k_alpha_greater | flags | reference << 8;
    const uint16_t tile_x = (uint16_t)(int16_t)-5;
    state.fragcoord_offset[0] = (int32_t)(control << 16 | tile_x);
    state.fragcoord_offset[1] = 9;
    state.color_exp_bias[0] = 3;
    state.color_exp_bias[1] = -1;
    state.color_exp_bias[2] = -100;
    state.color_exp_bias[3] = 100;
    return state;
}

void expect_constants(const s_gpu_graphics_state &state, Color alpha, Color patches, const std::string &what)
{
    MTLFunctionConstantValues *values = metal_pack_constant_values(metal_pack_fragment_constants(state));
    if (!expect(values != nil, what + ": there are constant values"))
        return;
    const Pipeline pipeline =
        make_pipeline(make_descriptor(make_function(k_full_screen, @"full_screen"),
                                      make_function(k_constants_fragment, @"constants", values)));
    if (pipeline.state == nil)
        return;
    const Picture picture = draw_plain(pipeline);
    expect_color(picture.pixel[0][0], alpha, what + ": alpha test");
    expect_color(picture.pixel[1][0], patches, what + ": color scales and fragment coordinate offset");
}

void test_fragment_constants()
{
    const Color patches = {8, 0.5, -5, 9};
    expect_constants(alpha_state(0, 0x80), {2, 5, 0x80, 0.25}, patches, "alpha test off");
    expect_constants(alpha_state(k_alpha_enabled, 0x10), {1, 5, 0x10, 0.25}, patches, "alpha test on, passing");
    expect_constants(alpha_state(k_alpha_enabled, 0x80), k_clear_color[0], k_clear_color[1], "alpha test on, failing");
    expect_constants({}, {2, 0, 0, 0.25}, {1, 1, 0, 0}, "a default state");
    const MetalPackFragmentConstants clamped = metal_pack_fragment_constants(alpha_state(0, 0));
    expect(clamped.color_scale[2] == ldexpf(1.0f, -32), "an exponent bias is at least -32");
    expect(clamped.color_scale[3] == ldexpf(1.0f, 31), "an exponent bias is at most 31");
    expect(make_function(k_full_screen, @"full_screen", metal_pack_constant_values(clamped)) != nil,
           "a function without the constants takes them");
}

NSString *const k_interface_vertex = @R"(
struct interface_vertex_out
{
    float4 wide [[user(locn0)]];
    float3 narrow [[user(locn1)]];
    float2 same [[user(locn2)]];
    float4 position [[position]];
};
vertex interface_vertex_out interface_vertex(uint index [[vertex_id]])
{
    interface_vertex_out out = {};
    out.wide = float4(1.0, 2.0, 3.0, 4.0);
    out.narrow = float3(5.0, 6.0, 7.0);
    out.same = float2(8.0, 9.0);
    out.position = float4(float2((index << 1) & 2, index & 2) * 2.0 - 1.0, 0.0, 1.0);
    return out;
}
)";

NSString *const k_interface_fragment = @R"(
struct interface_fragment_in
{
    float3 wide [[user(locn0)]];
    float4 narrow [[user(locn1)]];
    float2 same [[user(locn2)]];
    float4 missing [[user(locn5)]];
    float missing_scalar [[user(locn6)]];
};
struct interface_fragment_out
{
    float4 first [[color(0)]];
    float4 second [[color(1)]];
};
fragment interface_fragment_out interface_fragment(interface_fragment_in in [[stage_in]])
{
    interface_fragment_out out = {};
    out.first = float4(in.wide, in.same.x + dot(in.missing, float4(1.0)));
    out.second = float4(in.narrow.xyz, in.same.y + in.narrow.w + in.missing_scalar);
    return out;
}
)";

void test_stage_interface()
{
    const MetalStageInterface outputs = metal_stage_interface(k_interface_vertex, @"interface_vertex_out");
    const MetalStageInterface inputs = metal_stage_interface(k_interface_fragment, @"interface_fragment_in");
    const uint8_t written[k_metal_stage_locations] = {4, 3, 2}, read[k_metal_stage_locations] = {3, 4, 2, 0, 0, 4, 1};
    expect(memcmp(outputs.components, written, sizeof(written)) == 0, "the vertex function's locations and widths");
    expect(memcmp(inputs.components, read, sizeof(read)) == 0, "the fragment function's locations and widths");
    expect(metal_stage_interface(k_interface_fragment, @"interface_fragment_out").color_outputs == 3,
           "color outputs 0 and 1");
    expect(metal_stage_interface(k_full_screen, @"absent_out").color_outputs == 0, "no struct, no color outputs");

    NSString *matched = metal_matched_vertex_source(k_interface_vertex, @"interface_vertex", inputs);
    if (!expect(matched != nil, "the vertex function gets a matched source"))
        return;
    const Pipeline pipeline =
        make_pipeline(make_descriptor(make_function(matched, @"interface_vertex"),
                                      make_function(k_interface_fragment, @"interface_fragment")));
    if (pipeline.state == nil)
        return;
    const Picture picture = draw_plain(pipeline);
    expect_color(picture.pixel[0][0], {1, 2, 3, 8}, "a narrowed input, and zero for a missing one");
    expect_color(picture.pixel[1][0], {5, 6, 7, 9}, "a widened input, and zero for its last component");
}

void test_stage_interface_text()
{
    NSString *unchanged =
        metal_matched_vertex_source(k_interface_vertex, @"interface_vertex",
                                    metal_stage_interface(k_interface_vertex, @"interface_vertex_out"));
    expect([unchanged isEqualToString:k_interface_vertex], "a satisfied interface leaves the source as it is");
    MetalStageInterface missing;
    missing.components[5] = 4;
    NSString *padded = metal_matched_vertex_source(k_interface_vertex, @"interface_vertex", missing);
    NSString *wanted = [k_interface_vertex
        stringByReplacingOccurrencesOfString:@"[[position]];"
                                  withString:@"[[position]];\n    float4 h3_pad_locn5 [[user(locn5)]];"];
    expect([padded isEqualToString:wanted], "a missing location is padded with the text Xenos variants use");
    expect([metal_stage_padding_member(5, 4) isEqualToString:@"\n    float4 h3_pad_locn5 [[user(locn5)]];"],
           "the padding member Xenos variants append");
}

NSString *const k_single_output_fragment = @R"(
struct single_output_out
{
    float4 color [[color(0)]];
};
fragment single_output_out single_output()
{
    single_output_out out = {};
    out.color = float4(1.0, 2.0, 3.0, 4.0);
    return out;
}
)";

void add_target_to_source(MTLRenderPipelineColorAttachmentDescriptor *attachment)
{
    attachment.blendingEnabled = YES;
    attachment.sourceRGBBlendFactor = attachment.destinationRGBBlendFactor = MTLBlendFactorOne;
    attachment.sourceAlphaBlendFactor = attachment.destinationAlphaBlendFactor = MTLBlendFactorOne;
}

MTLRenderPipelineDescriptor *blended_descriptor(id<MTLFunction> fragment, uint32_t color_outputs)
{
    MTLRenderPipelineDescriptor *descriptor = make_descriptor(make_function(k_full_screen, @"full_screen"), fragment);
    for (uint32_t i = 0; i < k_targets; i++)
        add_target_to_source(descriptor.colorAttachments[i]);
    metal_pack_mask_missing_outputs(descriptor, color_outputs);
    return descriptor;
}

void expect_masked(MTLRenderPipelineColorAttachmentDescriptor *attachment, const std::string &what)
{
    expect(attachment.writeMask == MTLColorWriteMaskNone, what + " has no write mask");
    expect(!attachment.blendingEnabled, what + " does not blend");
}

void test_masked_output()
{
    const MetalStageInterface outputs = metal_stage_interface(k_single_output_fragment, @"single_output_out");
    expect(outputs.color_outputs == 1, "the fragment function writes color 0 only");
    MTLRenderPipelineDescriptor *descriptor =
        blended_descriptor(make_function(k_single_output_fragment, @"single_output"), 1);
    MTLRenderPipelineColorAttachmentDescriptor *written = descriptor.colorAttachments[0];
    expect(written.writeMask == MTLColorWriteMaskAll && written.blendingEnabled,
           "the written attachment keeps its blending");
    expect_masked(descriptor.colorAttachments[1], "the attachment without an output");
    const Pipeline pipeline = make_pipeline(descriptor);
    if (pipeline.state == nil)
        return;
    const Picture picture = draw_plain(pipeline);
    expect_color(picture.pixel[0][0], {6, 8, 10, 12}, "the written attachment");
    expect_color(picture.pixel[1][0], k_clear_color[1], "the attachment without an output");
}

void test_depth_only()
{
    MTLRenderPipelineDescriptor *descriptor = blended_descriptor(nil, k_no_color_outputs);
    for (uint32_t i = 0; i < k_targets; i++)
        expect_masked(descriptor.colorAttachments[i], "attachment " + std::to_string(i));
    const Pipeline pipeline = make_pipeline(descriptor);
    if (pipeline.state == nil)
        return;
    const Picture picture = draw_plain(pipeline);
    for (uint32_t i = 0; i < k_targets; i++)
        expect_color(picture.pixel[i][0], k_clear_color[i], "attachment " + std::to_string(i));
}

NSString *const k_threads_kernel = @R"(
struct threads_arguments
{
    device uint* sizes [[id(300)]];
};
kernel void threads(constant threads_arguments& set [[buffer(0)]], uint3 size [[threads_per_threadgroup]],
                    uint index [[thread_index_in_threadgroup]])
{
    set.sizes[index] = size.x * 100 + size.y * 10 + size.z;
}
)";

constexpr uint32_t k_spirv_header[] = {0x07230203, 0x00010500, 0, 8, 0};
constexpr uint32_t k_spirv_shader_capability[] = {2u << 16 | 17, 1};
constexpr uint32_t k_spirv_other_mode[] = {3u << 16 | 16, 4, 7};
constexpr uint32_t k_spirv_local_size_8_2_1[] = {6u << 16 | 16, 4, 17, 8, 2, 1};
constexpr uint32_t k_spirv_local_size_8_0_1[] = {6u << 16 | 16, 4, 17, 8, 0, 1};
constexpr uint32_t k_spirv_local_size_wrapping[] = {6u << 16 | 16, 4, 17, 0xffffffffu, 0xffffffffu, 0xffffffffu};
constexpr uint32_t k_default_threads = 64, k_thread_limit = 1024;

template <size_t count> void append_words(std::vector<uint32_t> &words, const uint32_t (&more)[count])
{
    words.insert(words.end(), more, more + count);
}

void dispatch_threads(id<MTLComputePipelineState> state, const MetalPackLayout &layout, const MetalPackGroup &group,
                      MTLSize threadgroup)
{
    id<MTLCommandBuffer> commands = [g_queue commandBuffer];
    id<MTLComputeCommandEncoder> encoder = [commands computeCommandEncoder];
    MetalPackResidency residency;
    metal_pack_begin_encoder(residency);
    [encoder setComputePipelineState:state];
    if (expect(metal_pack_bind_kernel(encoder, residency, layout, group), "the kernel binds"))
        [encoder dispatchThreadgroups:MTLSizeMake(1, 1, 1) threadsPerThreadgroup:threadgroup];
    [encoder endEncoding];
    finish(commands);
}

std::vector<uint32_t> spirv_module()
{
    std::vector<uint32_t> spirv;
    append_words(spirv, k_spirv_header);
    append_words(spirv, k_spirv_shader_capability);
    append_words(spirv, k_spirv_other_mode);
    return spirv;
}

template <size_t count> MTLSize threadgroup_size(const uint32_t (&local_size)[count], NSUInteger thread_limit)
{
    std::vector<uint32_t> spirv = spirv_module();
    append_words(spirv, local_size);
    return metal_pack_threadgroup_size(spirv.data(), spirv.size(), MTLSizeMake(k_default_threads, 1, 1), thread_limit);
}

bool is_size(MTLSize size, uint32_t width, uint32_t height, uint32_t depth)
{
    return size.width == width && size.height == height && size.depth == depth;
}

void test_threadgroup_size_limits()
{
    expect(is_size(threadgroup_size(k_spirv_local_size_8_2_1, 16), 8, 2, 1), "a size at the pipeline's limit is kept");
    expect(is_size(threadgroup_size(k_spirv_local_size_8_2_1, 15), k_default_threads, 1, 1),
           "a size past the pipeline's limit falls back to the default");
    expect(is_size(threadgroup_size(k_spirv_local_size_8_0_1, k_thread_limit), k_default_threads, 1, 1),
           "a size with an empty dimension falls back to the default");
    expect(is_size(threadgroup_size(k_spirv_local_size_wrapping, k_thread_limit), k_default_threads, 1, 1),
           "a size whose product wraps falls back to the default");
}

void test_threadgroup_size()
{
    const std::vector<uint32_t> undeclared = spirv_module();
    const MTLSize assumed = metal_pack_threadgroup_size(undeclared.data(), undeclared.size(),
                                                        MTLSizeMake(k_default_threads, 1, 1), k_thread_limit);
    expect(is_size(assumed, k_default_threads, 1, 1), "64 x 1 x 1 for a module that declares none");
    const MTLSize declared = threadgroup_size(k_spirv_local_size_8_2_1, k_thread_limit);
    if (!expect(is_size(declared, 8, 2, 1), "the declared 8 x 2 x 1"))
        return;

    MTLComputePipelineDescriptor *descriptor = [MTLComputePipelineDescriptor new];
    descriptor.computeFunction = make_function(k_threads_kernel, @"threads");
    MTLComputePipelineReflection *reflection = nil;
    NSError *error = nil;
    id<MTLComputePipelineState> state =
        [g_device newComputePipelineStateWithDescriptor:descriptor
                                                options:MTLPipelineOptionBindingInfo | MTLPipelineOptionBufferTypeInfo
                                             reflection:&reflection
                                                  error:&error];
    if (!expect(state != nil, "the kernel's pipeline: " + message_of(error)))
        return;
    uint32_t sizes[17] = {};
    id<MTLBuffer> written = make_buffer(sizes, sizeof(sizes));
    MetalPackGroup group;
    metal_pack_group_reset(group);
    if (!expect(write_buffer(group, 300, written), "the group takes the storage buffer"))
        return;
    dispatch_threads(state, metal_pack_layout(reflection.bindings, k_metal_pack_vertex_arguments), group, declared);
    memcpy(sizes, written.contents, sizeof(sizes));
    for (uint32_t i = 0; i < 16; i++)
        expect(sizes[i] == 821, "thread " + std::to_string(i) + " runs in an 8 x 2 x 1 group");
    expect(sizes[16] == 0, "no thread runs past the group");
}

void test_selected_strides()
{
    uint32_t strides[XENOS_VERTEX_MAX_STREAMS] = {20, 24, 28};
    const MetalPackStrides selected = metal_pack_selected_strides(strides, 0b101);
    strides[1] = 99;
    const MetalPackStrides unread_changed = metal_pack_selected_strides(strides, 0b101);
    strides[2] = 32;
    const MetalPackStrides read_changed = metal_pack_selected_strides(strides, 0b101);
    expect(selected.stream[0] == 20 && selected.stream[1] == 0 && selected.stream[2] == 28, "only read streams count");
    expect(memcmp(&selected, &unread_changed, sizeof(selected)) == 0, "an unread stream's stride makes no new state");
    expect(memcmp(&selected, &read_changed, sizeof(selected)) != 0, "a read stream's stride makes a new state");
}

void test_undrawable_module()
{
    expect(metal_pack_module_is_drawable(k_single_output_fragment), "an ordinary module is drawable");
    NSString *source = @"struct spvDescriptorSetBuffer1\n{\n    constant uint* spvBufferSizeConstants [[id(0)]];\n};\n";
    expect(!metal_pack_module_is_drawable(source), "a module that reads buffer sizes is refused");
}

void expect_math_mode(const char *name, MTLMathMode mode, MTLMathFloatingPointFunctions functions, bool is_fast)
{
    const std::string what = std::string("HALO3_METAL_MATH=") + (name != nullptr ? name : "(unset)");
    const MetalMathMode *math = metal_math_mode(name);
    if (!expect(math != nullptr, what + " is a math mode"))
        return;
    MTLCompileOptions *options = [MTLCompileOptions new];
    metal_set_math_mode(options, *math);
    expect(options.fastMathEnabled == is_fast, what + (is_fast ? " enables fast math" : " disables fast math"));
    if (@available(macOS 15.0, *)) {
        expect(options.mathMode == mode, what + " has math mode " + std::to_string(mode));
        expect(options.mathFloatingPointFunctions == functions,
               what + (functions == MTLMathFloatingPointFunctionsPrecise ? " has precise functions"
                                                                         : " has fast functions"));
    }
}

void test_math_modes()
{
    const MTLMathFloatingPointFunctions precise = MTLMathFloatingPointFunctionsPrecise;
    const MTLMathFloatingPointFunctions fast = MTLMathFloatingPointFunctionsFast;
    expect_math_mode(nullptr, MTLMathModeSafe, precise, false);
    expect_math_mode("", MTLMathModeSafe, precise, false);
    expect_math_mode("safe", MTLMathModeSafe, precise, false);
    expect_math_mode("relaxed", MTLMathModeRelaxed, precise, false);
    expect_math_mode("relaxed-fast-functions", MTLMathModeRelaxed, fast, false);
    expect_math_mode("fast", MTLMathModeFast, fast, true);
    for (const char *unknown : {"Relaxed", "relaxed ", "precise", "0"})
        expect(metal_math_mode(unknown) == nullptr, std::string("\"") + unknown + "\" is not a math mode");
    expect(strcmp(metal_math_mode(nullptr)->name, "safe") == 0, "no value is named safe");
}

struct Test {
    const char *name;
    void (*run)();
};

constexpr Test k_tests[] = {
    {"mixed argument buffer", test_mixed_argument_buffer},
    {"stages with different layouts", test_stages_with_different_layouts},
    {"unbound binding", test_unbound_binding},
    {"group limits", test_group_limits},
    {"group rewritten between draws", test_group_rewritten_between_draws},
    {"residency once per encoder", test_residency_is_declared_once_per_encoder},
    {"render residency declarations", test_render_residency_declarations},
    {"one declaration per encoder", test_one_declaration_per_encoder},
    {"kernel residency declarations", test_kernel_residency_declarations},
    {"layout fit", test_layout_fit},
    {"null vertex buffer", test_null_vertex_buffer},
    {"fragment constants", test_fragment_constants},
    {"stage interface", test_stage_interface},
    {"stage interface text", test_stage_interface_text},
    {"masked output", test_masked_output},
    {"depth only", test_depth_only},
    {"threadgroup size", test_threadgroup_size},
    {"threadgroup size limits", test_threadgroup_size_limits},
    {"selected strides", test_selected_strides},
    {"undrawable module", test_undrawable_module},
    {"math modes", test_math_modes},
};

}

int main()
{
    @autoreleasepool {
        g_device = MTLCreateSystemDefaultDevice();
        g_queue = [g_device newCommandQueue];
        uint32_t failed_tests = 0;
        for (const Test &test : k_tests) {
            g_test = test.name;
            const uint32_t before = g_failures;
            test.run();
            failed_tests += g_failures != before ? 1u : 0u;
            printf("%s %s\n", g_failures != before ? "FAILED" : "passed", test.name);
        }
        printf("%u checks, %u failures; %u of %zu tests failed\n", g_checks, g_failures, failed_tests,
               sizeof(k_tests) / sizeof(k_tests[0]));
        return g_failures == 0 ? 0 : 1;
    }
}
