// The file of a trace: records of what the host does to the card. The
// reference and the RTL's test bench both play it.
#ifndef TRACE_H
#define TRACE_H
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <string>
#include <vector>
enum : uint32_t {
    WRITE32, WRITE16, READ32,              // reads: `data` is what the reference returned
    CONFIG,                                // a write of configuration register 40h
    RETRACE,                               // wait for a vertical retrace
    CHECK,                                 // compare a buffer here, `address` 0 front, 1 back, 2 depth; `data` numbers them
    READ16, WRITE8
};
struct Record { uint32_t op, address, data; };
using Trace = std::vector<Record>;
inline Trace load(const std::string &name) {
    FILE *file = fopen(name.c_str(), "rb");
    if (!file) { fprintf(stderr, "%s: cannot open\n", name.c_str()); exit(1); }
    fseek(file, 0, SEEK_END);
    Trace trace(ftell(file) / sizeof(Record));
    rewind(file);
    if (fread(trace.data(), sizeof(Record), trace.size(), file) != trace.size()) exit(1);
    fclose(file);
    return trace;
}
inline void store(const std::string &name, const Trace &trace) {
    FILE *file = fopen(name.c_str(), "wb");
    if (!file || fwrite(trace.data(), sizeof(Record), trace.size(), file) != trace.size()) { fprintf(stderr, "%s: cannot write\n", name.c_str()); exit(1); }
    fclose(file);
}
#endif
