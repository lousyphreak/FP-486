// Reader for the traces that sim/la32_trace.h writes, grouped per sample.
#pragma once
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <fstream>
#include <iterator>
#include <stdexcept>
#include <string>
#include <vector>

namespace la32_trace {

struct Access {
    bool write;
    uint8_t partial;
    uint16_t address;
    uint8_t data;
};

struct Debug {
    uint8_t partial;
    uint32_t ram2[3];
    int32_t oo;
    uint8_t w46;
    int32_t prev;
    uint16_t w186, w187, w188;
};

struct Sample {
    uint32_t index;
    std::vector<Access> accesses;   // in order, each after its partial
    std::vector<Debug> debug;
    int16_t accum[4];               // channels 2, 3, 6, 7
    int16_t rv_input[2];            // after partials 4 and 20
    int16_t rv_output[2];
    uint8_t pwm;
    int16_t left, right;
    uint32_t irq_line;
    uint8_t irq_status[32];
};

inline std::vector<uint8_t> load_file(const char *path)
{
    std::ifstream file(path, std::ios::binary);
    if (!file) throw std::runtime_error(std::string("cannot open ") + path);
    return {std::istreambuf_iterator<char>{file}, {}};
}

class Reader {
public:
    explicit Reader(const char *path) : data_(load_file(path))
    {
        if (!data_.empty() && data_[0] == 'H') {
            pos_ = 5;
            for (auto &v : initial) v = get<uint32_t>();
        }
    }

    // The LA32 state memories the reference starts from, ram2[3][32].
    uint32_t initial[96] = {};

    // Next sample with its accesses; false at the end of the trace.
    bool next(Sample &s)
    {
        s.accesses.clear();
        s.debug.clear();
        while (pos_ < data_.size()) {
            char type = char(data_[pos_++]);
            uint32_t sample = get<uint32_t>();
            if (type == 'W' || type == 'R') {
                Access a;
                a.write = type == 'W';
                a.partial = get<uint8_t>();
                a.address = get<uint16_t>();
                a.data = get<uint8_t>();
                check(sample, expected_);
                s.accesses.push_back(a);
            } else if (type == 'D') {
                Debug d;
                d.partial = get<uint8_t>();
                for (auto &r : d.ram2) r = get<uint32_t>();
                d.oo = get<int32_t>();
                d.w46 = get<uint8_t>();
                d.prev = get<int32_t>();
                d.w186 = get<uint16_t>();
                d.w187 = get<uint16_t>();
                d.w188 = get<uint16_t>();
                check(sample, expected_);
                s.debug.push_back(d);
            } else if (type == 'S') {
                check(sample, expected_);
                s.index = sample;
                for (auto &v : s.accum) v = get<int16_t>();
                for (auto &v : s.rv_input) v = get<int16_t>();
                for (auto &v : s.rv_output) v = get<int16_t>();
                s.pwm = get<uint8_t>();
                s.left = get<int16_t>();
                s.right = get<int16_t>();
                s.irq_line = get<uint32_t>();
                for (auto &v : s.irq_status) v = get<uint8_t>();
                ++expected_;
                return true;
            } else {
                throw std::runtime_error("bad trace record");
            }
        }
        return false;
    }

private:
    template <typename T> T get()
    {
        if (pos_ + sizeof(T) > data_.size()) throw std::runtime_error("truncated trace");
        T v;
        std::memcpy(&v, &data_[pos_], sizeof(T));
        pos_ += sizeof(T);
        return v;
    }

    static void check(uint32_t sample, uint32_t expected)
    {
        if (sample != expected) throw std::runtime_error("trace samples out of order");
    }

    std::vector<uint8_t> data_;
    size_t pos_ = 0;
    uint32_t expected_ = 0;
};

}  // namespace la32_trace
