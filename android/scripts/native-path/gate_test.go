package idrugpath
import("context";"sync";"testing")
func TestOfflineCancelsAndRejectsStaleResult(t *testing.T){
 g:=New(); epoch,changed,ok:=g.Snapshot(); if !ok {t.Fatal("online")}
 g.Set(false); <-changed; <-epoch.Done()
 if g.Commit(epoch,func(){t.Fatal("stale committed")}) {t.Fatal("committed")}
 g.Set(true); fresh,_,ok:=g.Snapshot(); if !ok||fresh==epoch {t.Fatal("epoch reused")}
 if g.Commit(epoch,func(){t.Fatal("old committed after resume")}) {t.Fatal("committed")}
 if !g.Commit(fresh,func(){}){t.Fatal("fresh rejected")}
}
func TestConcurrentNetworkChangesAndObservations(t *testing.T){
 g:=New(); var wg sync.WaitGroup
 for i:=0;i<4;i++ {wg.Go(func(){for j:=0;j<1000;j++ {e,_,_:=g.Snapshot();g.Commit(e,func(){});g.Set(false);g.Set(true)}})}
 wg.Wait();g.Set(true);e,_,_:=g.Snapshot();if e.Err()!=nil {t.Fatal(context.Canceled)}
}
