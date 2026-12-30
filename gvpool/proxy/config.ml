(* mirage >= 4.9.0 & < 4.12.0 *)
open Mirage

let main =
  main
    ~packages:
      [
        package "vchan" ~min:"4.0.2";
        package "cstruct";
        package "mirage-qubes" ~min:"2.1.0";
        package "mirage-xen" ~min:"9.0.1";
      ]
    "Unikernel" job

let () = register "gvp-proxy" [ main ]
