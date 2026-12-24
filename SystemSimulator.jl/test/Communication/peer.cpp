#include "srt_ipc.h"
#include <cassert>
#include <cstdlib>

// One additional consumer and an independent producer. Never map Julia objects.
int main(int argc, char **argv) {
    assert(argc == 5);
    auto session = std::strtoull(argv[3],nullptr,10);
    auto schema = std::strtoull(argv[4],nullptr,10);
    auto *state = srt_channel_open(argv[1],session,schema,1,1,4,2,0);
    auto *command = srt_channel_open(argv[2],session,schema,2,1,4,2,0);
    assert(state && command);
    assert(srt_bind_reader(state,1)==SRT_OK && srt_bind_writer(command)==SRT_OK);
    srt_meta m{};
    double x;
    assert(srt_read_latest(state,&x,&m,UINT64_MAX,UINT64_MAX)==SRT_OK);
    assert(x==21 && m.step==7 && m.valid);
    x*=2;
    assert(srt_publish(command,&x,m.step,m.simulation_time,srt_now_ns(),1)==SRT_OK);
    srt_close(command);
    srt_close(state);
}
