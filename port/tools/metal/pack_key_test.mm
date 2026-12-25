#include "../../sdk/d3d/metal_pipeline.mm"

#include "pack_test_support.h"

namespace {

constexpr size_t k_named_bytes = offsetof(PsoKey, is_pack) + sizeof(PsoKey::is_pack);
constexpr uint8_t k_tails[] = {0x00, 0xff};

void test_keys_equal_but_for_their_tail_are_one_key();
void test_pack_keys_equal_but_for_their_tail_are_one_key();
void test_the_record_keeps_its_layout();
NSURL *written_list(const MetalPipelineState &state, const void *record);
PsoKey sample_key(bool is_pack);

void test_keys_equal_but_for_their_tail_are_one_key()
{
    MetalPipelineState state;
    const PsoKey key = sample_key(false);
    state.keys_url = written_list(state, &key);
    const std::vector<PsoKey> keys = keys_read(state);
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

void test_the_record_keeps_its_layout()
{
    expect(sizeof(PsoKey) == 200, "a key takes 200 bytes in a list");
    expect(offsetof(PsoKey, is_pack) == 192, "the fields of a key stay where they were");
}

NSURL *written_list(const MetalPipelineState &state, const void *record)
{
    const uint32_t header[4] = {k_keys_magic, keys_version(state), state.key_record_bytes, 0};
    NSMutableData *list = [NSMutableData dataWithBytes:header length:sizeof(header)];
    for (const uint8_t tail : k_tails) {
        NSMutableData *copy = [NSMutableData dataWithBytes:record length:state.key_record_bytes];
        memset((uint8_t *)copy.mutableBytes + k_named_bytes, tail, sizeof(PsoKey) - k_named_bytes);
        [list appendData:copy];
    }
    NSString *path = [NSTemporaryDirectory() stringByAppendingPathComponent:NSUUID.UUID.UUIDString];
    expect([list writeToFile:path atomically:NO], "a key list is written");
    return [NSURL fileURLWithPath:path];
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
        test_the_record_keeps_its_layout();
    }
    printf("%u checks, %u failures\n", g_checks, g_failures);
    return g_failures == 0 ? 0 : 1;
}
