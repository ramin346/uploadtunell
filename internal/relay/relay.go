// Package relay is an original, independently implemented XHTTP stream proxy.
// No CP-Tunnel code, binary, remote management, or telemetry is used.
package relay

import (
 "context"
 "crypto/tls"
 "crypto/x509"
 "errors"
 "fmt"
 "log/slog"
 "net"
 "net/http"
 "net/http/httputil"
 "net/url"
 "os"
 "strings"
 "time"
)
type Config struct {
 Role string `json:"role"`
 Mode string `json:"mode,omitempty"`
 PublicListen string `json:"public_listen"`
 PublicCert string `json:"public_cert"`
 PublicKey string `json:"public_key"`
 Paths []string `json:"paths"`
 BackhaulListen string `json:"backhaul_listen,omitempty"`
 BackhaulAddress string `json:"backhaul_address,omitempty"`
 BackhaulName string `json:"backhaul_name,omitempty"`
 CACert string `json:"ca_cert"`
 ClientCert string `json:"client_cert,omitempty"`
 ClientKey string `json:"client_key,omitempty"`
 BackhaulCert string `json:"backhaul_cert,omitempty"`
 BackhaulKey string `json:"backhaul_key,omitempty"`
 XrayAddress string `json:"xray_address,omitempty"`
}
func (c Config) Validate() error {
 if c.Mode!="" && c.Mode!="split" && c.Mode!="full" {return errors.New("mode must be split or full")}
 if c.Role!="upload" && c.Role!="exit" {return errors.New("role must be upload or exit")}
 if c.PublicListen=="" || c.PublicCert=="" || c.PublicKey=="" || c.CACert=="" {return errors.New("public listen, cert/key, and CA are required")}
 if len(c.Paths)==0 {return errors.New("at least one allowed XHTTP path is required")}
 for _,p:=range c.Paths {if !strings.HasPrefix(p,"/")||p=="/"||strings.ContainsAny(p,"?#")||strings.Contains(p,"//"){return fmt.Errorf("invalid XHTTP path: %q",p)}}
 if c.Role=="upload"&&(c.BackhaulAddress==""||c.BackhaulName==""||c.ClientCert==""||c.ClientKey==""){return errors.New("upload requires backhaul address/name and mTLS client cert/key")}
 if c.Role=="exit"&&(c.BackhaulListen==""||c.BackhaulCert==""||c.BackhaulKey==""||c.XrayAddress==""){return errors.New("exit requires backhaul listener/cert/key and Xray address")}
 return nil
}
func Allowed(paths []string,p string) bool {
 for _,allowed:=range paths {if p==allowed||strings.HasPrefix(p,strings.TrimSuffix(allowed,"/")+"/"){return true}}
 return false
}
func loadCA(filename string)(*x509.CertPool,error){
 b,err:=os.ReadFile(filename);if err!=nil{return nil,err}
 p:=x509.NewCertPool();if !p.AppendCertsFromPEM(b){return nil,errors.New("invalid CA PEM")};return p,nil
}
func handler(paths []string,method string,target *url.URL,transport http.RoundTripper,logger *slog.Logger)http.Handler{
 proxy:=httputil.NewSingleHostReverseProxy(target)
 proxy.Transport=transport
 proxy.FlushInterval=-1
 proxy.Director=nil
 proxy.Rewrite=func(r *httputil.ProxyRequest){
  r.SetURL(target)
  for _,h:=range []string{"Forwarded","X-Forwarded-For","X-Forwarded-Host","X-Forwarded-Proto"}{r.Out.Header.Del(h)}
 }
 proxy.ErrorHandler=func(w http.ResponseWriter,r *http.Request,err error){logger.Warn("upstream failure","err",err.Error());http.Error(w,"upstream unavailable",http.StatusBadGateway)}
 return http.HandlerFunc(func(w http.ResponseWriter,r *http.Request){
  if !Allowed(paths,r.URL.Path){http.NotFound(w,r);return}
  if r.Method!=method && !(method=="GET, POST" && (r.Method==http.MethodGet || r.Method==http.MethodPost)){w.Header().Set("Allow",method);http.Error(w,"method not allowed",http.StatusMethodNotAllowed);return}
  proxy.ServeHTTP(w,r)
 })
}
func server(addr string,h http.Handler,t *tls.Config)*http.Server{
 return &http.Server{Addr:addr,Handler:h,TLSConfig:t,ReadHeaderTimeout:10*time.Second,IdleTimeout:2*time.Minute,MaxHeaderBytes:16<<10}
}
func Run(ctx context.Context,c Config,logger *slog.Logger)error{
 if err:=c.Validate();err!=nil{return err}
 pool,err:=loadCA(c.CACert);if err!=nil{return err}
 publicTLS:=&tls.Config{MinVersion:tls.VersionTLS12,NextProtos:[]string{"h2","http/1.1"}}
 method:=http.MethodPost
 if c.Mode=="full"{method="GET, POST"}
 var servers []*http.Server
 if c.Role=="upload"{
  cert,err:=tls.LoadX509KeyPair(c.ClientCert,c.ClientKey);if err!=nil{return err}
  transport:=&http.Transport{
   TLSClientConfig:&tls.Config{MinVersion:tls.VersionTLS12,RootCAs:pool,ServerName:c.BackhaulName,Certificates:[]tls.Certificate{cert},NextProtos:[]string{"h2","http/1.1"}},
   ForceAttemptHTTP2:true,MaxIdleConns:256,MaxIdleConnsPerHost:128,IdleConnTimeout:90*time.Second,
   DialContext:func(ctx context.Context,network,addr string)(net.Conn,error){
    return (&net.Dialer{Timeout:10*time.Second,KeepAlive:30*time.Second}).DialContext(ctx,"tcp",c.BackhaulAddress)
   },
  }
  target,_:=url.Parse("https://"+c.BackhaulName)
  servers=append(servers,server(c.PublicListen,handler(c.Paths,method,target,transport,logger),publicTLS))
 }else{
  backhaulTLS:=&tls.Config{MinVersion:tls.VersionTLS12,ClientAuth:tls.RequireAndVerifyClientCert,ClientCAs:pool,NextProtos:[]string{"h2","http/1.1"}}
  target,_:=url.Parse("http://"+c.XrayAddress)
  transport:=&http.Transport{MaxIdleConns:256,MaxIdleConnsPerHost:128,IdleConnTimeout:90*time.Second,DisableCompression:true}
  servers=append(servers,
   server(c.BackhaulListen,handler(c.Paths,method,target,transport,logger),backhaulTLS),
   server(c.PublicListen,handler(c.Paths,http.MethodGet,target,transport,logger),publicTLS),
  )
 }
 type result struct{name string;err error}
 results:=make(chan result,len(servers))
 for i,s:=range servers {
  cert,key:=c.PublicCert,c.PublicKey
  if c.Role=="exit"&&i==0{cert,key=c.BackhaulCert,c.BackhaulKey}
  go func(s *http.Server,cert,key string){logger.Info("listening","address",s.Addr,"role",c.Role);results<-result{s.Addr,s.ListenAndServeTLS(cert,key)}}(s,cert,key)
 }
 select {
 case <-ctx.Done():
  sc,cancel:=context.WithTimeout(context.Background(),15*time.Second);defer cancel()
  for _,s:=range servers {if err:=s.Shutdown(sc);err!=nil{logger.Warn("shutdown error","err",err)}}
  return nil
 case r:=<-results:
  if !errors.Is(r.err,http.ErrServerClosed){return fmt.Errorf("listener %s: %w",r.name,r.err)}
  return nil
 }
}
