// Non-audio payload with arbitrary zeros and multiple frames per press.
#include <unistd.h>
#include <stdint.h>
#include <string.h>
int main(int argc, char **argv) {
    if (!geteuid() || argc!=5 || strcmp(argv[1],"convert") || strcmp(argv[2],"-s") ||
        strcmp(argv[3],"-f") || strcmp(argv[4],"tpdr")) return 1;
    uint8_t data[24577];
    for (unsigned i=0;i<sizeof data;++i) data[i]=(uint8_t)i;
    if (write(1,data,sizeof data)!=(ssize_t)sizeof data) return 2;
    for (;;) pause();
}
