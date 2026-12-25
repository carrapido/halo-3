#include <stdint.h>
#include <zlib.h>

struct PackStream {
    const uint8_t *next_in;
    uint32_t avail_in, total_in;
    uint8_t *next_out;
    uint32_t avail_out, total_out;
};

extern "C" int PORT_MS_ABI z_inflateInit2_(PackStream *stream, int, const char *, int)
{
    stream->total_out = 0;
    return Z_OK;
}

extern "C" int PORT_MS_ABI z_inflate(PackStream *stream, int)
{
    uLongf bytes = stream->avail_out;
    const int result = uncompress(stream->next_out, &bytes, stream->next_in, stream->avail_in);
    stream->total_out = (uint32_t)bytes;
    stream->avail_out -= (uint32_t)bytes;
    stream->avail_in = 0;
    return result == Z_OK ? Z_STREAM_END : result;
}

extern "C" int PORT_MS_ABI z_inflateEnd(PackStream *) { return Z_OK; }
