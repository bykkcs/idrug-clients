#include <stdint.h>

void *DrugGeoTables(const void *, int, const void *, int, int *);
void *DrugCompile(const void *, int, int *);
void *DrugCompilePackage(const void *, int, const void *, int, int *);
int DrugStart(const void *, int, int);
// Reserve a unique epoch before the last Swift admission check. Cancellation
// invalidates both a blocked DNS lookup and packet callbacks from that session.
uint64_t DrugStartEpoch(void);
void DrugCancelStart(void);
int DrugStartAtEpoch(const void *, int, int, uint64_t);
int DrugFeedAtEpoch(const void *, int, uint64_t);
int DrugFeedBatchAtEpoch(const void *, const uint16_t *, int, uint64_t);
int DrugReadBatchAtEpoch(void *, int, uint16_t *, int, uint64_t);
void DrugStop(void);
int DrugFeed(const void *, int);
int DrugRead(void *, int);
int DrugReadBatch(void *, int, uint16_t *, int);
void DrugNetworkChanged(int);
void DrugSetSleep(int);
int DrugLastError(void *, int);
int DrugRecentLogs(void *, int);
void DrugClearLogs(void);
void DrugOpenHistory(const char *directory, int (*prune)(uint64_t));
void DrugRecordWriteRetry(uint64_t epoch, int packetCount, int dropped);
int DrugHistoryPage(int action, uint64_t cursor, void *buf, int size);
void DrugHistoryStage(const char *name, int attempt, uint64_t footprint, int code);
void DrugSetIPC(int port, const char *token);
void DrugSetLogLevel(int verbose);
void DrugAppendTunnelEvent(const char *line);
void DrugRecordMemoryBeat(int force);
int DrugReadCoreStatsJSON(void *buf, int capBytes, uint64_t sent, uint64_t received);

#include <mach/mach.h>
void DrugMemorySample(uint64_t footprint, int action, int holdGrowth, int restrictFlows);

typedef struct {
    uint64_t current;
    uint64_t peak;
} DrugMemory;

static inline DrugMemory DrugReadMemory(void) {
    task_vm_info_data_t info = {0};
    mach_msg_type_number_t count = TASK_VM_INFO_COUNT;
    if (task_info(mach_task_self(), TASK_VM_INFO, (task_info_t)&info, &count) != KERN_SUCCESS ||
        count < TASK_VM_INFO_REV1_COUNT) return (DrugMemory){0, 0};
    // Lifetime footprint includes native code, Swift and Go, even between IPC samples.
    uint64_t peak = 0;
    if (count >= TASK_VM_INFO_REV3_COUNT && info.ledger_phys_footprint_peak > 0) {
        peak = (uint64_t)info.ledger_phys_footprint_peak;
    }
    return (DrugMemory){info.phys_footprint, peak};
}

static inline uint64_t DrugFootprint(void) {
    return DrugReadMemory().current;
}
