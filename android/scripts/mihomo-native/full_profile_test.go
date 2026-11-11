package main

import (
 "encoding/json"
 "net/netip"
 "os"
 "path/filepath"
 "testing"
 C "github.com/metacubex/mihomo/constant"
 "github.com/metacubex/mihomo/tunnel"
)

// Execute the compiled rules in the real native engine, without contacting
// production endpoints. Internal DNS must not be hijacked back into itself.
func TestFullProfileRoutingAndDnsIsolation(t *testing.T) {
 dir:=os.Getenv("IDRUG_MIHOMO_FIXTURES");if dir=="" {t.Skip("compiler fixtures required")}
 b,err:=os.ReadFile(filepath.Join(dir,"mihomo-0.json"));if err!=nil{t.Fatal(err)}
 var doc map[string]any;if err=json.Unmarshal(b,&doc);err!=nil{t.Fatal(err)}
 doc["socks-port"]=0;delete(doc,"listeners")
 b,_=json.Marshal(doc)
 PhysicalNetworkAvailable(false);defer PhysicalNetworkAvailable(true)
 if err=Start(string(b),t.TempDir(),testController{});err!=nil{t.Fatal(err)}
 defer Stop()
 cases:=[]struct{host,ip string;port,inport uint16;want string}{
  {"2ip.ru","203.0.113.9",443,20001,"DIRECT"},
  {"telegram.org","95.24.1.1",443,20001,"auto-entry"},
  {"youtube.com","95.24.1.1",443,20001,"auto-entry"},
  {"tiktok.com","203.0.113.9",443,20001,"auto-entry"},
  {"","10.0.0.1",80,20001,"DIRECT"},
  {"","77.88.8.8",53,0,"DIRECT"},
  {"","77.88.8.8",53,20001,"idrug-dns"},
  {"","1.1.1.1",443,0,"auto-entry"},
 }
 for _,c:=range cases {
  metadata:=&C.Metadata{Host:c.host,DstIP:netip.MustParseAddr(c.ip),DstPort:c.port,InPort:c.inport,NetWork:C.TCP}
  actual:=""
  for _,r:=range tunnel.Rules(){if ok,target:=r.Match(metadata,C.RuleMatchHelper{});ok{actual=target;break}}
  if actual!=c.want{t.Errorf("%s %s:%d inbound=%d -> %s, want %s",c.host,c.ip,c.port,c.inport,actual,c.want)}
 }
}
