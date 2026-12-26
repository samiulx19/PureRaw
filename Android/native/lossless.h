#pragma once
#include <array>
#include <vector>
#include <cstdint>
#include <stdexcept>
#include <cstring>
#include <cmath>
#include <algorithm>

namespace pure {
inline void check(bool ok, const char* why) {
    if (!ok) throw std::runtime_error(why);
}
struct Bytes {
    const uint8_t* p;
    size_t n;
    bool little = false;
    Bytes slice(size_t offset, size_t length) const {
        check(offset<=n && length<=n-offset,"Truncated field");
        return {p+offset,length,little};
    }
    uint32_t get(size_t pos,int k) const {
        auto b=slice(pos,k);
        uint32_t v=0;
        for(int i=0;i<k;i++) v=v*256+b.p[little?k-1-i:i];
        return v;
    }
    uint16_t u16(size_t pos) const {return get(pos,2);}
    uint32_t u32(size_t pos) const {return get(pos,4);}
    bool tryReal(size_t pos, double& out) const {
        if (pos > n || 8 > n - pos) return false;
        uint64_t hi = little ? uint64_t(u32(pos + 4)) : uint64_t(u32(pos));
        uint64_t lo = little ? uint64_t(u32(pos)) : uint64_t(u32(pos + 4));
        uint64_t bits = (hi << 32) | lo;
        double d = 0.0;
        memcpy(&d, &bits, 8);
        if (!std::isfinite(d)) return false;
        out = d;
        return true;
    }
    double real(size_t pos) const {
        double d = 0.0;
        check(tryReal(pos, d), "Nonfinite opcode");
        return d;
    }
};

// DNG SOF3 subset: equal sampling, predictor 1, no restart intervals or point shift.
struct Lossless {
    Bytes src;
    size_t pos=0;
    uint32_t bits=0;
    int available=0;
    struct Huffman {
        int limit[17]{},base[17]{},value[256]{};
        uint16_t fast[1024]{};
        void load(Bytes b) {
            int code=0,k=0;
            for(int i=1;i<=16;i++){
                int count=b.get(i,1);
                base[i]=k-code;
                limit[i]=code+count;
                check(limit[i]<=(1<<i) && k+count<=256,"Invalid Huffman table");
                for(int j=0;j<count;j++,code++,k++){
                    value[k]=b.get(17+k,1);
                    check(value[k]<=16,"Invalid residual length");
                    if(i<=10) for(int m=code<<(10-i);m<((code+1)<<(10-i));m++)
                        fast[m]=(i<<8)|value[k];
                }
                code*=2;
            }
            check(b.n==size_t(17+k),"Combined Huffman tables unsupported");
        }
    } table[4];
    void fill(int count){
        while(available<count){
            check(pos<src.n,"Short lossless tile");
            uint8_t v=src.p[pos++];
            if(v==255) check(pos<src.n && src.p[pos++]==0,"Unexpected JPEG marker");
            bits=(bits<<8)|v;
            available+=8;
        }
    }
    int take(int count){
        fill(count);
        available-=count;
        return (bits>>available)&((1u<<count)-1);
    }
    int delta(const Huffman& h){
        int len=-1;
        if(pos+4<src.n){
            fill(10);
            int entry=h.fast[(bits>>(available-10))&1023];
            if(entry){ available-=entry>>8; len=entry&255; }
        }
        if(len<0){
            int c=0;
            for(int i=1;i<=16;i++){
                c=c*2+take(1);
                if(c<h.limit[i]){len=h.value[c+h.base[i]];break;}
            }
        }
        check(len>=0,"Bad residual code");
        if(len==0) return 0;
        if(len==16) return -32768;
        int v=take(len);
        return v<(1<<(len-1))?v+1-(1<<len):v;
    }
    void decode(uint16_t* dest,int stride,int w,int h){
        src.little=false;
        check(src.u16(0)==0xffd8,"Missing SOI");
        pos=2;
        int precision=0,channels=0,ids[4]{},select[4]{};
        for(;;){
            int marker=src.u16(pos),length=src.u16(pos+2);
            check(length>=2,"JPEG length");
            Bytes b=src.slice(pos+4,length-2);
            pos+=2+length;
            if(marker==0xffc3){
                precision=b.get(0,1);
                channels=b.get(5,1);
                check(precision>=2 && precision<=16 && channels>=1 && channels<=4 &&
                      b.u16(1)==h && b.u16(3)*channels==w,"Unsupported SOF3 geometry");
                for(int i=0;i<channels;i++){
                    ids[i]=b.get(6+3*i,1);
                    check(b.get(7+3*i,1)==17,"Subsampled SOF3");
                }
            } else if(marker==0xffc4){
                unsigned t=b.get(0,1);
                check(t<4,"Bad table index");
                table[t].load(b);
            } else if(marker==0xffda){
                check(channels && b.get(0,1)==unsigned(channels) &&
                      b.get(1+2*channels,3)==65536,"Unsupported lossless predictor");
                for(int i=0;i<channels;i++){
                    select[i]=b.get(2+2*i,1)>>4;
                    check(select[i]<4 && int(b.get(1+2*i,1))==ids[i],"Bad scan selector");
                }
                break;
            } else throw std::runtime_error("Unsupported JPEG segment");
        }
        for(int y=0;y<h;y++){
            auto row=dest+y*stride;
            for(int x=0;x<w;x++){
                int pred=x>=channels?row[x-channels]:(y?row[x-stride]:1<<(precision-1));
                int sample=pred+delta(table[select[x%channels]]);
                check(sample>=0 && sample<(1<<precision),"Invalid sensor code");
                row[x]=uint16_t(sample);
            }
        }
        check(src.u16(pos)==0xffd9,"Missing EOI");
    }
};
}
