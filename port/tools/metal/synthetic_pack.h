#pragma once

#include <stdint.h>
#include <stdio.h>
#include <string.h>
#include <zlib.h>

#include <algorithm>
#include <map>
#include <string>
#include <tuple>
#include <vector>

#include "../../shaders/shader_pack.h"
#include "../../shaders/xenos_spirv_abi.h"

using Bytes = std::vector<uint8_t>;

enum SpirvModel : uint32_t {
    k_model_vertex = 0,
    k_model_tess_control = 1,
    k_model_tess_evaluation = 2,
    k_model_fragment = 4,
};

struct SyntheticModule {
    uint32_t model;
    std::vector<uint32_t> spirv;
    std::string msl;
    uint64_t hash;
};

struct SyntheticShader {
    uint32_t kind, stage, entry_point, vertex_type;
    std::string name;
    uint32_t module;
    std::vector<s_shader_pack_input> inputs;
};

template <typename T> void append_bytes(Bytes &out, const T &value)
{
    const uint8_t *bytes = reinterpret_cast<const uint8_t *>(&value);
    out.insert(out.end(), bytes, bytes + sizeof(value));
}

inline Bytes compressed(const void *data, size_t size)
{
    uLongf packed_size = compressBound((uLong)size);
    Bytes packed(packed_size);
    compress(packed.data(), &packed_size, (const Bytef *)data, (uLong)size);
    packed.resize(packed_size);
    return packed;
}

inline std::vector<uint32_t> spirv_of(uint32_t model, uint32_t serial, const std::vector<uint32_t> &execution_modes)
{
    constexpr uint32_t k_shader = 1, k_tessellation = 3;
    const bool is_tessellation = model == k_model_tess_control || model == k_model_tess_evaluation;
    std::vector<uint32_t> words = {0x07230203u, 0x00010000u, serial, 4u, 0u};
    words.insert(words.end(), {2u << 16 | 17u, is_tessellation ? k_tessellation : k_shader});
    words.insert(words.end(), {5u << 16 | 15u, model, 1u, 0x6e69616du, 0u});
    words.insert(words.end(), execution_modes.begin(), execution_modes.end());
    words.insert(words.end(), {5u << 16 | 54u, 2u, 1u, 0u, 3u});
    return words;
}

inline uint64_t module_hash_of(const std::vector<uint32_t> &spirv)
{
    const uint8_t *bytes = reinterpret_cast<const uint8_t *>(spirv.data());
    uint64_t hash = 0xcbf29ce484222325ull;
    for (size_t i = 0; i < spirv.size() * sizeof(uint32_t); i++)
        hash = (hash ^ bytes[i]) * 0x100000001b3ull;
    return hash;
}

inline std::string with_function_name(std::string msl, uint64_t hash)
{
    char name[32];
    snprintf(name, sizeof(name), "h3_module_%016llx", (unsigned long long)hash);
    for (size_t at = msl.find('@'); at != std::string::npos; at = msl.find('@', at))
        msl.replace(at, 1, name);
    return msl;
}

class SyntheticPack {
public:
    uint32_t add_module(uint32_t model, const std::string &msl, const std::vector<uint32_t> &execution_modes = {})
    {
        const std::vector<uint32_t> spirv = spirv_of(model, (uint32_t)modules_.size(), execution_modes);
        const uint64_t hash = module_hash_of(spirv);
        modules_.push_back({model, spirv, with_function_name(msl, hash), hash});
        return (uint32_t)modules_.size() - 1;
    }

    void add_shader(const SyntheticShader &shader) { shaders_.push_back(shader); }

    Bytes version_2() const
    {
        std::vector<SyntheticShader> sorted = shaders_;
        std::sort(sorted.begin(), sorted.end(), [](const SyntheticShader &a, const SyntheticShader &b) {
            return std::tie(a.kind, a.name, a.entry_point, a.stage) < std::tie(b.kind, b.name, b.entry_point, b.stage);
        });
        Bytes strings = {0}, records, shaders, blob;
        const Bytes modules = module_table(blob);
        for (const SyntheticShader &shader : sorted)
            append_shader(shader, shaders, records, strings);
        while (strings.size() % 4 != 0)
            strings.push_back(0);
        s_shader_pack_file_header h = {};
        h.magic = SHADER_PACK_MAGIC;
        h.version = SHADER_PACK_VERSION;
        h.header_size = sizeof(h);
        h.module_count = (uint32_t)modules_.size();
        h.shader_count = (uint32_t)sorted.size();
        h.record_count = (uint32_t)(records.size() / sizeof(s_shader_pack_file_record));
        h.string_size = (uint32_t)strings.size();
        h.blob_size = (uint32_t)blob.size();
        h.module_offset = sizeof(h);
        h.shader_offset = h.module_offset + (uint32_t)modules.size();
        h.record_offset = h.shader_offset + (uint32_t)shaders.size();
        h.string_offset = h.record_offset + (uint32_t)records.size();
        h.blob_offset = h.string_offset + (uint32_t)strings.size();
        h.microcode_offset = h.cbuffer_offset = h.gather_offset = h.sampler_offset = h.blob_offset;
        h.file_size = h.blob_offset + h.blob_size;
        const Bytes tables = joined({modules, shaders, records, strings});
        h.table_crc32 = (uint32_t)crc32(0, tables.data(), (uInt)tables.size());
        Bytes file;
        append_bytes(file, h);
        return joined({file, tables, blob});
    }

    Bytes version_3(uint32_t tess_vertex_helper, uint32_t tess_control_helper) const
    {
        Bytes blob;
        const Bytes tables = joined({module_table(blob), Bytes(4)});
        s_shader_pack_file_header_v3 h = {};
        h.magic = SHADER_PACK_MAGIC;
        h.version = SHADER_PACK_VERSION_XENOS;
        h.header_size = sizeof(h);
        h.abi_version = XE_ABI_VERSION;
        h.module_count = (uint32_t)modules_.size();
        h.module_offset = sizeof(h);
        h.string_size = 4;
        h.string_offset = h.module_offset + (uint32_t)tables.size() - h.string_size;
        h.blob_offset = h.module_offset + (uint32_t)tables.size();
        h.blob_size = (uint32_t)blob.size();
        h.xenos_offset = h.texture_offset = h.element_offset = h.def_offset = h.stream_offset = h.blob_offset;
        h.rect_gs_offset = h.blob_offset;
        h.tess_vs_module = tess_vertex_helper;
        h.tess_tcs_module = tess_control_helper;
        h.file_size = h.blob_offset + h.blob_size;
        h.table_crc32 = (uint32_t)crc32(0, tables.data(), (uInt)tables.size());
        Bytes file;
        append_bytes(file, h);
        return joined({file, tables, blob});
    }

    Bytes msl_archive() const
    {
        constexpr uint32_t k_magic = 0x534D3348u, k_version = 1, k_header = 64, k_entry = 32;
        std::map<uint64_t, const SyntheticModule *> by_hash;
        for (const SyntheticModule &module : modules_)
            if (!module.msl.empty())
                by_hash[module.hash] = &module;
        Bytes table, blob;
        for (const auto &[hash, module] : by_hash) {
            const Bytes packed = compressed(module->msl.data(), module->msl.size());
            const uint32_t text_crc = (uint32_t)crc32(0, (const Bytef *)module->msl.data(), (uInt)module->msl.size());
            append_bytes(table, hash);
            for (uint32_t word : {(uint32_t)blob.size(), (uint32_t)packed.size(), (uint32_t)module->msl.size(), text_crc,
                                  module->model, 0u})
                append_bytes(table, word);
            blob.insert(blob.end(), packed.begin(), packed.end());
        }
        Bytes header;
        for (uint32_t word : {k_magic, k_version, k_header, (uint32_t)by_hash.size(), k_header, k_entry,
                              k_header + (uint32_t)table.size(), (uint32_t)XE_ABI_VERSION})
            append_bytes(header, word);
        header.resize(k_header);
        return joined({header, table, blob});
    }

private:
    Bytes module_table(Bytes &blob) const
    {
        Bytes table;
        for (const SyntheticModule &module : modules_) {
            const uint32_t size = (uint32_t)(module.spirv.size() * sizeof(uint32_t));
            const Bytes packed = compressed(module.spirv.data(), size);
            s_shader_pack_file_module entry = {};
            entry.blob_offset = (uint32_t)blob.size();
            entry.compressed_size = (uint32_t)packed.size();
            entry.spirv_size = size;
            entry.spirv_crc32 = (uint32_t)crc32(0, (const Bytef *)module.spirv.data(), size);
            entry.hash_lo = (uint32_t)module.hash;
            entry.hash_hi = (uint32_t)(module.hash >> 32);
            append_bytes(table, entry);
            blob.insert(blob.end(), packed.begin(), packed.end());
        }
        return table;
    }

    static void append_shader(const SyntheticShader &shader, Bytes &shaders, Bytes &records, Bytes &strings)
    {
        s_shader_pack_file_shader entry = {};
        entry.kind = (uint8_t)shader.kind;
        entry.stage = (uint8_t)shader.stage;
        entry.entry_point = (uint8_t)shader.entry_point;
        entry.vertex_type = (uint8_t)shader.vertex_type;
        entry.explicit_index = 0xffff;
        entry.name_offset = append_string(strings, shader.name);
        entry.name_hash = shader_pack_hash_name(shader.name.c_str());
        entry.module_index = shader.module;
        entry.first_record = (uint32_t)(records.size() / sizeof(s_shader_pack_file_record));
        entry.input_count = (uint16_t)shader.inputs.size();
        append_bytes(shaders, entry);
        for (const s_shader_pack_input &input : shader.inputs) {
            s_shader_pack_file_record record = {};
            record.name_offset = append_string(strings, input.semantic);
            record.name_hash = shader_pack_hash_name(input.semantic);
            record.a = input.location;
            record.b = input.component_count | input.base_type << 8;
            append_bytes(records, record);
        }
    }

    static uint32_t append_string(Bytes &strings, const std::string &text)
    {
        const uint32_t offset = (uint32_t)strings.size();
        strings.insert(strings.end(), text.c_str(), text.c_str() + text.size() + 1);
        return offset;
    }

    static Bytes joined(const std::vector<Bytes> &parts)
    {
        Bytes whole;
        for (const Bytes &part : parts)
            whole.insert(whole.end(), part.begin(), part.end());
        return whole;
    }

    std::vector<SyntheticModule> modules_;
    std::vector<SyntheticShader> shaders_;
};

inline bool write_file(const std::string &path, const Bytes &bytes)
{
    FILE *file = fopen(path.c_str(), "wb");
    if (file == nullptr)
        return false;
    const bool is_written = fwrite(bytes.data(), 1, bytes.size(), file) == bytes.size();
    return fclose(file) == 0 && is_written;
}
