#include "../../sdk/d3d/metal_pipeline.mm"

#include "pack_test_support.h"

namespace {

constexpr size_t k_named_bytes = offsetof(PsoKey, is_pack) + sizeof(PsoKey::is_pack);
constexpr uint8_t k_tails[] = {0x00, 0xff};
constexpr uint32_t k_class_of_no_draw = 11;

void test_keys_equal_but_for_their_tail_are_one_key();
void test_pack_keys_equal_but_for_their_tail_are_one_key();
void test_a_listed_key_no_draw_gives_is_not_read();
void test_the_record_keeps_its_layout();
void test_every_state_a_draw_keys_is_the_state_of_a_draw();
void test_depth_and_stencil_of_a_listed_key_are_one_image();
void test_a_list_shorter_than_its_header_is_started_again();
void test_a_record_of_another_length_is_not_appended();
void test_an_archive_is_named_after_its_compile_variant();
uint32_t refused_states_of(MetalBackend &b, uint32_t color_format);
PsoKey drawn_key(MetalBackend &b, uint32_t color_format, uint32_t blends, uint32_t topology);
MetalBackend &backend_blending_every_format();
uint32_t blends_every_format(s_gpu_backend *gpu, uint32_t format);
NSURL *written_list(const MetalPipelineState &state, const void *record);
NSURL *written_keys(const MetalPipelineState &state, const std::vector<PsoKey> &keys);
NSMutableData *list_header(const MetalPipelineState &state);
NSURL *written_file(NSData *bytes);
NSURL *temporary_file();
PsoKey sample_key(bool is_pack);

void test_keys_equal_but_for_their_tail_are_one_key()
{
    MetalPipelineState state;
    const PsoKey key = sample_key(false);
    state.keys_url = written_list(state, &key);
    const std::vector<PsoKey> keys = keys_read(backend_blending_every_format(), state);
    expect(keys.size() == 1, std::to_string(keys.size()) + " keys read from two records of one key");
}

void test_pack_keys_equal_but_for_their_tail_are_one_key()
{
    MetalPipelineState state;
    state.draws_pack = true;
    state.key_record_bytes = sizeof(PackKeyRecord);
    PackKeyRecord record = {};
    record.key = sample_key(true);
    state.keys_url = written_list(state, &record);
    const std::vector<PackKeyRecord> records = pack_keys_read(state);
    if (!expect(records.size() == 2, "two records are read"))
        return;
    expect(PsoKeyEqual{}(records[0].key, records[1].key), "keys of equal fields are equal");
    expect(PsoKeyHash{}(records[0].key) == PsoKeyHash{}(records[1].key), "keys of equal fields have one hash");
}

void test_a_listed_key_no_draw_gives_is_not_read()
{
    MetalPipelineState state;
    PsoKey of_no_draw = sample_key(false);
    of_no_draw.vertex = 3;
    of_no_draw.topology_class = k_class_of_no_draw;
    PsoKey of_a_kernel = {};
    of_a_kernel.vertex = 4;
    of_a_kernel.topology_class = k_compute_key;
    state.keys_url = written_keys(state, {sample_key(false), of_no_draw, of_a_kernel});
    const std::vector<PsoKey> keys = keys_read(backend_blending_every_format(), state);
    expect(keys.size() == 2, std::to_string(keys.size()) +
                                 " keys read from a draw's key, a kernel's key and a key of a class no draw has");
    expect(state.listed_keys_refused == 1,
           std::to_string(state.listed_keys_refused) + " keys counted as refused, for the one no draw gives");
}

void test_the_record_keeps_its_layout()
{
    expect(sizeof(PsoKey) == 200, "a key takes 200 bytes in a list");
    expect(offsetof(PsoKey, is_pack) == 192, "the fields of a key stay where they were");
    expect(offsetof(PsoKey, layout) == 16, "pack_backend_test.sh writes the hash of a listed recipe at byte 16 of its key");
    expect(offsetof(PsoKey, topology_class) == 32 && offsetof(PsoKey, color_formats) == 36 &&
               offsetof(PsoKey, blend) == 52,
           "pack_backend_test.sh patches the class, the first colour format and the first blend enable of a listed "
           "key at bytes 32, 36 and 52");
    expect(sizeof(PackKeyRecord) == 696 && offsetof(PackKeyRecord, recipe) == sizeof(PsoKey),
           "a pack record is a key and then its recipe, 696 bytes");
    const size_t named_element_bytes = offsetof(s_xenos_d3d_vertex_element, usage_index) + sizeof(uint8_t);
    expect(offsetof(PackRecipe, declaration) + sizeof(s_xenos_vertex_declaration) == sizeof(PackRecipe) &&
               named_element_bytes < sizeof(s_xenos_d3d_vertex_element),
           "the last byte of a pack record is padding of its last declaration element, as pack_backend_test.sh "
           "takes it to be");
}

void test_every_state_a_draw_keys_is_the_state_of_a_draw()
{
    MetalBackend &b = backend_blending_every_format();
    uint32_t refused = 0;
    for (uint32_t format = 0; format < k_gpu_format_count; format++)
        if ((metal_format_info(format).flags & k_never_a_color_target) == 0)
            refused += refused_states_of(b, format);
    expect(refused == 0, std::to_string(refused) + " states a draw keys are refused as listed keys");
}

void test_depth_and_stencil_of_a_listed_key_are_one_image()
{
    MetalBackend &b = backend_blending_every_format();
    PsoKey key = drawn_key(b, k_gpu_format_b8g8r8a8_unorm, 0, k_gpu_topology_triangle_list);
    expect(key.depth_format != 0 && key.depth_format == key.stencil_format && is_state_of_a_draw(b, key),
           "a draw's depth and stencil are one format, and it is the state of a draw");
    key.depth_format = (uint32_t)MTLPixelFormatDepth32Float;
    expect(!is_state_of_a_draw(b, key), "a depth format other than the stencil format is no state of a draw");
    key.depth_format = key.stencil_format = (uint32_t)MTLPixelFormatBGRA8Unorm;
    expect(!is_state_of_a_draw(b, key), "a colour format as depth and stencil is no state of a draw");
    key.depth_format = key.stencil_format = (uint32_t)MTLPixelFormatDepth32Float;
    expect(!is_state_of_a_draw(b, key), "a stencil format without stencil is no state of a draw");
}

void test_a_list_shorter_than_its_header_is_started_again()
{
    MetalPipelineState state;
    state.keys_url = written_file([NSData dataWithBytes:"torn" length:4]);
    FILE *list = keys_append_file(state);
    if (!expect(list != nullptr, "a 4 byte list opens for appending"))
        return;
    fclose(list);
    state.keys_file = nullptr;
    expect(is_key_list(state, [NSData dataWithContentsOfURL:state.keys_url]),
           "a 4 byte list is a key list's header once it is opened for appending");
}

void test_a_record_of_another_length_is_not_appended()
{
    MetalBackend &b = backend_blending_every_format();
    MetalPipelineState state;
    state.keys_url = temporary_file();
    state.queue = dispatch_queue_create("pack_key_test", DISPATCH_QUEUE_SERIAL);
    b.pipeline_state = &state;
    const PsoKey key = sample_key(false);
    keys_append(b, key, nullptr, [NSData dataWithBytes:&key length:sizeof(key) / 2]);
    keys_append(b, key, nullptr, [NSData dataWithBytes:&key length:sizeof(key)]);
    dispatch_sync(state.queue, ^{});
    if (state.keys_file != nullptr)
        fclose(state.keys_file);
    b.pipeline_state = nullptr;
    const NSUInteger listed_bytes = [NSData dataWithContentsOfURL:state.keys_url].length;
    expect(listed_bytes == k_keys_header_bytes + sizeof(key),
           "half a record and then a whole one leave " + std::to_string(listed_bytes) + " bytes, not a header and " +
               "one record");
}

void test_an_archive_is_named_after_its_compile_variant()
{
    MetalPipelineState state;
    state.math = metal_math_mode(nullptr);
    state.power = metal_power_function(nullptr);
    expect(archive_name(state, "metal3-pack-pipelines-v1.bin") == "metal3-pack-pipelines-v1.bin",
           "the default compile settings keep an archive's name");
    state.math = metal_math_mode("relaxed");
    const std::string relaxed = archive_name(state, "metal3-pack-pipelines-v1.bin");
    expect(relaxed == "metal3-pack-pipelines-v1-relaxed-power-exp2.bin",
           "relaxed math names its archive " + relaxed);
}

uint32_t refused_states_of(MetalBackend &b, uint32_t color_format)
{
    uint32_t refused = 0;
    for (const uint32_t blends : {0u, 1u})
        for (uint32_t topology = k_gpu_topology_point_list; topology <= k_gpu_topology_patch_list; topology++)
            refused += is_state_of_a_draw(b, drawn_key(b, color_format, blends, topology)) ? 0u : 1u;
    return refused;
}

PsoKey drawn_key(MetalBackend &b, uint32_t color_format, uint32_t blends, uint32_t topology)
{
    s_gpu_graphics_state state;
    gpu_graphics_state_default(&state, color_format, k_gpu_format_d32_sfloat_s8_uint);
    state.blend[0].enable = blends;
    state.topology = topology;
    PsoKey key = {};
    pso_key(b, state, key);
    return key;
}

MetalBackend &backend_blending_every_format()
{
    static s_gpu_backend_ops ops = {};
    static MetalBackend *backend = new MetalBackend{};
    ops.format_blendable_filterable = blends_every_format;
    backend->base.ops = &ops;
    return *backend;
}

uint32_t blends_every_format(s_gpu_backend *, uint32_t) { return 1; }

NSURL *written_list(const MetalPipelineState &state, const void *record)
{
    NSMutableData *list = list_header(state);
    for (const uint8_t tail : k_tails) {
        NSMutableData *copy = [NSMutableData dataWithBytes:record length:state.key_record_bytes];
        memset((uint8_t *)copy.mutableBytes + k_named_bytes, tail, sizeof(PsoKey) - k_named_bytes);
        [list appendData:copy];
    }
    return written_file(list);
}

NSURL *written_keys(const MetalPipelineState &state, const std::vector<PsoKey> &keys)
{
    NSMutableData *list = list_header(state);
    [list appendBytes:keys.data() length:keys.size() * sizeof(PsoKey)];
    return written_file(list);
}

NSMutableData *list_header(const MetalPipelineState &state)
{
    const uint32_t header[4] = {k_keys_magic, keys_version(state), state.key_record_bytes, 0};
    return [NSMutableData dataWithBytes:header length:sizeof(header)];
}

NSURL *written_file(NSData *bytes)
{
    NSURL *file = temporary_file();
    expect([bytes writeToURL:file atomically:NO], "a key list is written");
    return file;
}

NSURL *temporary_file()
{
    return [NSURL fileURLWithPath:[NSTemporaryDirectory() stringByAppendingPathComponent:NSUUID.UUID.UUIDString]];
}

PsoKey sample_key(bool is_pack)
{
    PsoKey key = {};
    key.vertex = 1;
    key.fragment = 2;
    key.topology_class = 3;
    key.color_formats[0] = 70;
    key.is_pack = is_pack ? 1u : 0u;
    return key;
}

}

int main()
{
    @autoreleasepool {
        test_keys_equal_but_for_their_tail_are_one_key();
        test_pack_keys_equal_but_for_their_tail_are_one_key();
        test_a_listed_key_no_draw_gives_is_not_read();
        test_the_record_keeps_its_layout();
        test_every_state_a_draw_keys_is_the_state_of_a_draw();
        test_depth_and_stencil_of_a_listed_key_are_one_image();
        test_a_list_shorter_than_its_header_is_started_again();
        test_a_record_of_another_length_is_not_appended();
        test_an_archive_is_named_after_its_compile_variant();
    }
    printf("%u checks, %u failures\n", g_checks, g_failures);
    return g_failures == 0 ? 0 : 1;
}
