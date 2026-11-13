package dns

import (
    "context"
    "errors"
    "sync"
    "testing"
    "time"
    dnsfeature "github.com/xtls/xray-core/features/dns"
)

type blockedSharedDNS struct{
    cache *CacheController
    started chan struct{}
    once sync.Once
}
func(s *blockedSharedDNS)getCacheController()*CacheController{return s.cache}
func(s *blockedSharedDNS)sendQuery(ctx context.Context,errs chan<- error,_ string,_ dnsfeature.IPOption){
    s.once.Do(func(){close(s.started)})
    go func(){<-ctx.Done();errs<-ctx.Err()}()
}

func TestIDrugDNSSharedWaiterHonorsOwnCancellation(t *testing.T){
    s:=&blockedSharedDNS{cache:NewCacheController("test",false,false,0),started:make(chan struct{})}
    defer s.cache.close()
    leader,cancelLeader:=context.WithCancel(context.Background())
    defer cancelLeader()
    firstDone:=make(chan struct{})
    go func(){defer close(firstDone);fetch(leader,s,"slow.idrug.test.",dnsfeature.IPOption{IPv4Enable:true})}()
    <-s.started
    waiter,cancelWaiter:=context.WithTimeout(context.Background(),20*time.Millisecond)
    defer cancelWaiter()
    result:=make(chan error,1)
    go func(){_,_,err:=fetch(waiter,s,"slow.idrug.test.",dnsfeature.IPOption{IPv4Enable:true});result<-err}()
    select{
    case err:=<-result:if !errors.Is(err,context.DeadlineExceeded){t.Fatalf("waiter error: %v",err)}
    case <-time.After(200*time.Millisecond):t.Fatal("cancelled DNS waiter remained blocked behind another query")
    }
    select{case <-firstDone:t.Fatal("a waiter cancelled the shared leader");default:}
    cancelLeader()
    select{case <-firstDone:case <-time.After(time.Second):t.Fatal("DNS owner did not exit")}
}
