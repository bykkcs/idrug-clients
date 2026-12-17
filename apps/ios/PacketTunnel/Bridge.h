#include <stdint.h>

void *DrugGeoTables(const void *, int, const void *, int, int *);
void *DrugCompile(const void *, int, int *);
void *DrugCompilePackage(const void *, int, const void *, int, int *);
int DrugStart(const void *, int, int);
void DrugStop(void);
int DrugFeed(const void *, int);
int DrugRead(void *, int);
int DrugReadBatch(void *, int, uint16_t *, int);
void DrugNetworkChanged(int);
void DrugSetSleep(int);
int DrugLastError(void *, int);
int DrugRecentLogs(void *, int);
void DrugClearLogs(void);

#include <mach/mach.h>
static inline uint64_t DrugFootprint(void) {
    task_vm_info_data_t info = {0};
    mach_msg_type_number_t count = TASK_VM_INFO_COUNT;
    if (task_info(mach_task_self(), TASK_VM_INFO, (task_info_t)&info, &count) != KERN_SUCCESS ||
        count < TASK_VM_INFO_REV1_COUNT) return 0;
    return info.phys_footprint;
}
