package main

import (
 "encoding/json"
 "io"
 "os"
 "sync"
 "strings"
 "net"
 "github.com/amnezia-vpn/amneziawg-go/v3/device"
 "github.com/amnezia-vpn/amneziawg-go/v3/conn"
 wg "github.com/amnezia-vpn/amneziawg-go/v3/tun"
 "github.com/xtls/xray-core/proxy/tun"
)

type applePort struct {
 *tun.PacketPort
 events chan wg.Event
 once sync.Once
 mtu int
}
func(p *applePort)File()*os.File{return nil}
func(p *applePort)MTU()(int,error){return p.mtu,nil}
func(p *applePort)Events()<-chan wg.Event{return p.events}
func(p *applePort)BatchSize()int{return 1}
func(p *applePort)Close()error{
 p.once.Do(func(){p.PacketPort.Close();close(p.events)})
 return nil
}
func(p *applePort)Read(b [][]byte,s []int,off int)(int,error){
 if len(b)==0||len(s)==0||len(b[0])<off{return 0,io.ErrShortBuffer}
 data,err:=p.ReadPacket(b[0][off:])
 if err!=nil{return 0,err}
 s[0]=len(data)
 return 1,nil
}
func(p *applePort)Write(b [][]byte,off int)(int,error){
 for i,v:=range b{
 if len(v)<off{return i,io.ErrShortBuffer}
 if err:=p.WritePacket(nil,v[off:]);err!=nil && err!=io.ErrShortWrite{return i,err}
 }
 return len(b),nil
}
var wire *device.Device
type wireConfig struct { UAPI string; MTU int }
func startWire(raw []byte)int {
 var c wireConfig
 if json.Unmarshal(raw,&c)!=nil||c.UAPI==""{return 0}
 if c.MTU<1280||c.MTU>1500{return -1}
 lines:=strings.Split(c.UAPI,"\n")
 for i,v:=range lines{
 if name,ok:=strings.CutPrefix(v,"endpoint=");ok {
 addr,err:=net.ResolveUDPAddr("udp",name)
 if err!=nil||addr.IP==nil||addr.Port==0{return -1}
 lines[i]="endpoint="+addr.String()
 }
 }
 port,err:=tun.NewTun(nil)
 if err!=nil{return -1}
 p:=&applePort{PacketPort:port.(*tun.PacketPort),events:make(chan wg.Event),mtu:c.MTU}
 d:=device.NewDevice(p,conn.NewDefaultBind(),device.NewLogger(device.LogLevelSilent,""))
 if d.IpcSet(strings.Join(lines,"\n"))!=nil||d.Up()!=nil{d.Close();return -1}
 wire=d
 return 1
}
