// 仅用于单 isolate 长播测试。一次内核查询获取同一时刻的各项计数。
#include <mach/mach.h>
#include <stdint.h>

const uint64_t *flow_vm_sample(void) {
    static uint64_t sample[7];
    task_vm_info_data_t vm = {0};
    mach_msg_type_number_t count = TASK_VM_INFO_COUNT;
    if (task_info(mach_task_self(), TASK_VM_INFO, (task_info_t)&vm, &count)
            != KERN_SUCCESS || count < TASK_VM_INFO_REV1_COUNT) {
        return NULL;
    }
    sample[0] = vm.phys_footprint;
    sample[1] = vm.resident_size;
    sample[2] = vm.internal;
    sample[3] = vm.external;
    sample[4] = vm.compressed;
    sample[5] = vm.reusable;
    sample[6] = vm.compressed_lifetime;
    return sample;
}
