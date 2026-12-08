package relay

import(
 "io"
 "log/slog"
 "net/http"
 "net/http/httptest"
 "net/url"
 "strings"
 "testing"
)
func TestAllowed(t *testing.T){
 for _,tc:=range []struct{path string;want bool}{
  {"/connect/shop",true},{"/connect/shop/session/1",true},{"/connect/shopping",false},{"/admin",false},{"/",false},
 }{if got:=Allowed([]string{"/connect/shop"},tc.path);got!=tc.want{t.Errorf("%s: got %t want %t",tc.path,got,tc.want)}}
}
func TestProxyAndRestrictions(t *testing.T){
 backend:=httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter,r *http.Request){
  if r.Header.Get("X-Forwarded-For")!=""{t.Error("forwarding spoof")}
  data,err:=io.ReadAll(r.Body);if err!=nil{t.Error(err)}
  _,_=w.Write(data)
 }));defer backend.Close()
 target,_:=url.Parse(backend.URL)
 front:=httptest.NewServer(handler([]string{"/connect/shop"},http.MethodPost,target,http.DefaultTransport,slog.New(slog.NewTextHandler(io.Discard,nil))));defer front.Close()
 body:=strings.Repeat("data",40000)
 resp,err:=http.Post(front.URL+"/connect/shop/session","application/octet-stream",strings.NewReader(body));if err!=nil{t.Fatal(err)}
 got,_:=io.ReadAll(resp.Body);resp.Body.Close()
 if resp.StatusCode!=200||string(got)!=body{t.Fatalf("status %d size %d",resp.StatusCode,len(got))}
 bad,_:=http.Get(front.URL+"/private");bad.Body.Close();if bad.StatusCode!=404{t.Fatal("unexpected route")}
 wrong,_:=http.Get(front.URL+"/connect/shop");wrong.Body.Close();if wrong.StatusCode!=405{t.Fatal("unexpected method")}
}
func TestValidation(t *testing.T){
 c:=Config{Role:"upload",PublicListen:":443",PublicCert:"c",PublicKey:"k",CACert:"ca",Paths:[]string{"/connect/shop"},BackhaulAddress:"127.0.0.1:9443",BackhaulName:"backhaul.internal",ClientCert:"cc",ClientKey:"ck"}
 if err:=c.Validate();err!=nil{t.Fatal(err)}
 c.Paths=[]string{"/"};if c.Validate()==nil{t.Fatal("root proxy allowed")}
}
