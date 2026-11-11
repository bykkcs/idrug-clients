package splithttp

import (
 "fmt"
 "os"
 "runtime"
 "testing"
 "time"
 "github.com/xtls/xray-core/common/log"
)
type idrugSoakSilentLog struct{}
func(idrugSoakSilentLog)Handle(log.Message){}
func(idrugSoakSilentLog)Severity()log.Severity{return log.Severity_Error}

// Explicit Linux network/resource endurance lab. Never runs in an Android app.
func TestIDrugLongTransportSoak(t *testing.T){
 raw:=os.Getenv("IDRUG_TRANSPORT_SOAK_DURATION")
 if raw==""{t.Skip("opt-in transport endurance lab")}
 duration,err:=time.ParseDuration(raw)
 if err!=nil||duration<=0{t.Fatal("invalid soak duration")}
 log.RegisterHandler(idrugSoakSilentLog{})
 cases:=[]func(*testing.T){TestIDrugDozeRetirementDrainsActiveXHTTP,TestIDrugDozeRetirementClosesIdleAndDoesNotPoll,TestIDrugRuntimeCloseRetiresDrainingXMUXClient,TestIDrugWaitReadCloserRetiresLateResponse}
 sample:=func()(uint64,int,int){runtime.GC();var m runtime.MemStats;runtime.ReadMemStats(&m);fds,_:=os.ReadDir("/proc/self/fd");return m.HeapAlloc,runtime.NumGoroutine(),len(fds)}
 cycle:=func(n int){for i,test:=range cases{if !t.Run(fmt.Sprintf("cycle%d-case%d",n,i),test){t.FailNow()}}}
 for n:=0;n<5;n++{cycle(n)}
 time.Sleep(100*time.Millisecond)
 baseHeap,baseGo,baseFD:=sample()
 started:=time.Now()
 var cycles int
 for time.Since(started)<duration{
  cycles++;cycle(cycles+5)
  time.Sleep(400*time.Millisecond)
  if cycles%100==0{
   heap,goroutines,fds:=sample()
   fmt.Printf("splithttp elapsed=%v cycles=%d heap=%d goroutines=%d fds=%d baseline=%d/%d/%d\n",time.Since(started).Round(time.Second),cycles,heap,goroutines,fds,baseHeap,baseGo,baseFD)
   if heap>baseHeap+32*1024*1024||goroutines>baseGo+16||fds>baseFD+8{t.Fatalf("resource growth heap=%d goroutines=%d fds=%d",heap,goroutines,fds)}
  }
 }
 time.Sleep(100*time.Millisecond)
 heap,goroutines,fds:=sample()
 fmt.Printf("splithttp COMPLETE elapsed=%v cycles=%d heap=%d goroutines=%d fds=%d baseline=%d/%d/%d\n",time.Since(started).Round(time.Second),cycles,heap,goroutines,fds,baseHeap,baseGo,baseFD)
}
