package tun

import (
 "io"
 "sync"
 "sync/atomic"
)

type PacketPort struct {
 In, Out chan []byte
 Done chan struct{}
 once sync.Once
}
var Active atomic.Pointer[PacketPort]
func NewTun(*Config)(Tun,error){
 p:=&PacketPort{In:make(chan []byte,128),Out:make(chan []byte,128),Done:make(chan struct{})}
 if !Active.CompareAndSwap(nil,p){return nil,io.ErrClosedPipe}
 return p,nil
}
func(p *PacketPort) Start()error{return nil}
func(p *PacketPort) Name()(string,error){return "packetFlow",nil}
func(p *PacketPort) Index()(int,error){return 0,nil}
func(p *PacketPort) Close()error{
 p.once.Do(func(){Active.CompareAndSwap(p,nil);close(p.Done)})
 return nil
}
func(p *PacketPort) ReadPacket(b []byte)([]byte,error){
 select{
 case <-p.Done:return nil,io.EOF
 case v:=<-p.In:
 if len(v)>len(b){return nil,io.ErrShortBuffer}
 return b[:copy(b,v)],nil
 }
}
func(p *PacketPort) WritePacket(h,b []byte)error{
 v:=make([]byte,len(h)+len(b));copy(v,h);copy(v[len(h):],b)
 select{
 case <-p.Done:return io.ErrClosedPipe
 case p.Out<-v:return nil
 default:return io.ErrShortWrite
 }
}
