#include <stdint.h>

int DrugStart(const void *, int);
void DrugStop(void);
int DrugFeed(const void *, int);
int DrugRead(void *, int);
int DrugReadBatch(void *, int, uint16_t *, int);
void DrugNetworkChanged(int);
void DrugSetSleep(int);
