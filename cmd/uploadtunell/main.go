package main

import (
 "context"
 "encoding/json"
 "flag"
 "fmt"
 "log/slog"
 "os"
 "os/signal"
 "syscall"

 "github.com/ramin346/uploadtunell/internal/relay"
)

func main() {
 configFile:=flag.String("config","/etc/uploadtunell/config.json","path to JSON configuration")
 check:=flag.Bool("check",false,"validate configuration and exit")
 flag.Parse()
 b,err:=os.ReadFile(*configFile);if err!=nil{fatal(err)}
 var c relay.Config
 if err:=json.Unmarshal(b,&c);err!=nil{fatal(err)}
 if err:=c.Validate();err!=nil{fatal(err)}
 if *check {fmt.Println("configuration valid");return}
 logger:=slog.New(slog.NewTextHandler(os.Stderr,&slog.HandlerOptions{Level:slog.LevelInfo}))
 ctx,stop:=signal.NotifyContext(context.Background(),os.Interrupt,syscall.SIGTERM);defer stop()
 if err:=relay.Run(ctx,c,logger);err!=nil{fatal(err)}
}
func fatal(err error){fmt.Fprintln(os.Stderr,"error:",err);os.Exit(1)}
