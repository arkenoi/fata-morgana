let () =
  Logs.set_level (Some Logs.Info);
  Logs.set_reporter (Logs_fmt.reporter ~app:Fmt.stdout ~dst:Fmt.stdout ());
  Sys.set_signal Sys.sigpipe Sys.Signal_ignore;
  Lwt_main.run (Unikernel.start ())
