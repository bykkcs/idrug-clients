package conf
import (
 "encoding/json"
 "testing"
)
func TestIDrugBurstRejectsUnboundedSamplingAndOverflowBeforeStartup(t *testing.T) {
 for _,raw:=range []string{
  `{"sampling":2000000000,"interval":"1m"}`,
  `{"sampling":2,"interval":"2562047h"}`,
 } {
  var config HealthCheckSettings
  if err:=json.Unmarshal([]byte(raw),&config);err!=nil{t.Fatal(err)}
  if _,err:=config.Build();err==nil{t.Fatalf("unsafe burst settings accepted: %s",raw)}
 }
 for _,raw:=range []string{`{}`,`{"sampling":10,"interval":"1m","timeout":"5s"}`} {
  var config HealthCheckSettings
  if err:=json.Unmarshal([]byte(raw),&config);err!=nil{t.Fatal(err)}
  if _,err:=config.Build();err!=nil{t.Fatalf("ordinary settings rejected: %v",err)}
 }
}
