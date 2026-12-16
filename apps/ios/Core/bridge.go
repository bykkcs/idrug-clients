package main
import "C"
import (
 "runtime/debug"
 "sync"
 "unsafe"
 "github.com/xtls/xray-core/core"
 _ "github.com/xtls/xray-core/main/distro/all"
 "github.com/xtls/xray-core/proxy/tun"
)
var mu sync.Mutex
var instance *core.Instance

//export DrugStart
func DrugStart(data unsafe.Pointer,n C.int) C.int {
 mu.Lock();defer mu.Unlock()
 if instance!=nil || wire!=nil || n<=0{return -1}
 debug.SetMemoryLimit(22<<20)
 debug.SetGCPercent(60)
 raw:=C.GoBytes(data,n)
 if code:=startWire(raw);code!=0{return C.int(code-1)}
 x,err:=core.StartInstance("json",raw)
 if err!=nil || tun.Active.Load()==nil{
 if p:=tun.Active.Load();p!=nil{p.Close()}
 if x!=nil{x.Close()}
 return -2
 }
 instance=x
 return 0
}

//export DrugStop
func DrugStop(){
 mu.Lock();defer mu.Unlock()
 if wire!=nil{wire.Close();wire=nil;return}
 if p:=tun.Active.Load();p!=nil{p.Close()}
 if instance!=nil{instance.Close();instance=nil}
}

//export DrugFeed
func DrugFeed(data unsafe.Pointer,n C.int) C.int{
 p:=tun.Active.Load()
 if p==nil||n<1||n>65535{return -1}
 select{case p.In<-C.GoBytes(data,n):return n;default:return 0}
}

//export DrugRead
func DrugRead(data unsafe.Pointer,n C.int) C.int{
 p:=tun.Active.Load()
 if p==nil{return -1}
 select{case <-p.Done:return -1
 case v:=<-p.Out:
 if len(v)>int(n){return 0}
 return C.int(copy(unsafe.Slice((*byte)(data),int(n)),v))}
}
func main(){}
