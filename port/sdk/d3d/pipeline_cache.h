#ifndef PORT_D3D_PIPELINE_CACHE_H
#define PORT_D3D_PIPELINE_CACHE_H

// The renderer's on-disk pipeline files (gpu_device.cpp): the backend's pipeline cache blob behind a header of its own,
// and the pipeline keys the frontend's prewarm replays. Included after the host CRT.
struct s_pipeline_cache_header {
    uint32_t magic, version, size, hash;
};
static const uint32_t k_pipeline_cache_magic = 0x43503348u; // H3PC
static const uint32_t k_pipeline_cache_version = 1;

struct s_xe_key_file_header {
    uint32_t magic, version, key_size, pack, count, hash;
};
static const uint32_t k_xe_key_magic = 0x4b503348u; // H3PK
static const uint32_t k_xe_key_version = 2;
static const uint32_t k_xe_key_capacity = 8192;

#ifdef __cplusplus
extern "C" {
#endif
uint32_t gpu_hash_bytes(uint32_t hash, const void *data, size_t size);
#ifdef __cplusplus
}
#endif

static inline uint32_t pipeline_pack_signature(uint32_t version, uint32_t abi, uint32_t modules, uint32_t count,
                                               uint32_t tess_vs, uint32_t tess_tcs)
{
    const uint32_t header[] = {version, abi, modules, count, tess_vs, tess_tcs};
    return gpu_hash_bytes(2166136261u, header, sizeof(header));
}

static inline uint32_t pipeline_shader_signature(uint32_t hash, uint32_t module, uint32_t stage, uint32_t model,
                                                 uint32_t flags, uint32_t outputs, uint32_t inputs,
                                                 uint32_t bytes, const char *name)
{
    const uint32_t mapping[] = {module, stage, model, flags, outputs, inputs, bytes};
    return gpu_hash_bytes(gpu_hash_bytes(hash, mapping, sizeof(mapping)), name, strlen(name) + 1);
}

// The key file of a pack: version 2 (Performance) packs by their table checksum, Xenos packs by one name.
static inline void pipeline_seed_filename(char name[64], uint32_t abi, uint32_t crc)
{
    if (!abi)
        snprintf(name, 64, "pipeline_keys.v2.%08x.bin", crc);
    else
        snprintf(name, 64, "pipeline_keys.bin");
}

// Locations shared by the launcher probe and the replay queue. Try the seed
// beside the selected pack first, then the one shipped beside the executable.
static inline int pipeline_seed_path(char *out, size_t capacity, const char *pack,
                                     const char *exe_dir, const char *name, unsigned index)
{
    if (index == 0) {
        if (!pack || !*pack) return 0;
        const char *base = pack;
        for (const char *c = pack; *c; ++c)
            if (*c == '/') base = c + 1;
        size_t prefix = (size_t)(base - pack);
        if (prefix + strlen(name) >= capacity) return 0;
        memcpy(out, pack, prefix);
        memcpy(out + prefix, name, strlen(name) + 1);
    } else {
        if (!*exe_dir || strlen(exe_dir) + 1 + strlen(name) >= capacity) return 0;
        snprintf(out, capacity, "%s/%s", exe_dir, name);
    }
    return 1;
}

#endif
