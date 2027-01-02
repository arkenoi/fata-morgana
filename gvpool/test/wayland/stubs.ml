(* Stands in for what unikernel.ml uses of MirageOS, Qubes and Xen, so that the
   proxy's own code runs here as an ordinary process (build.sh). Settings:

   GVP_DOMID          its number, and the name of the picture's file in GVP_GRANTS
   GVP_GRANTS         folder that stands for the pages lent to the backend, as
                      with gvpoold's --fake-grants
   GVP_SHM            the same for dom0, see grants.c
   GVP_BRIDGE         gvpoold's socket
   GVP_LAYOUT         file with the keyboard layout, which QubesDB has on Qubes
   GVP_APP            what dom0 asks for: tor-browser or tor-browser-safer
   VCHAN_SOCKET_DIR   as for Qubes' libvchan-socket *)
open Lwt.Infix

let env = Sys.getenv

module Io_page = struct
  let file = ref ""

  let get n =
    let rec free name = if Sys.file_exists name then free (name ^ "n") else name in
    file := free (Filename.concat (env "GVP_GRANTS") (env "GVP_DOMID"));
    let fd = Unix.openfile !file [ O_RDWR; O_CREAT ] 0o666 in
    Unix.fchmod fd 0o666;
    Unix.ftruncate fd (n * 4096);
    let a = Unix.map_file fd Bigarray.char Bigarray.c_layout true [| n * 4096 |] in
    Unix.close fd;
    Cstruct.of_bigarray (Bigarray.array1_of_genarray a)

  let to_pages c = List.init (Cstruct.length c / 4096) (fun i -> Cstruct.sub c (i * 4096) 4096)
  let to_cstruct p = p
end

module Xen_os = struct
  module Xen = struct
    module Gntref = struct
      let to_int32 = Int32.of_int
    end

    module Export = struct
      let next = ref 1000

      (* the table with patches/0001: 64 pages of 512, 8 of them reserved *)
      let num_free_grants () = (64 * 512) - 8 - (!next - 1000)

      let get_n n =
        let first = !next in
        next := first + n;
        Lwt.return (List.init n (fun i -> first + i))

      let grant_access ~domid ~writable:_ r (page : Cstruct.t) =
        if domid = 0 && page.off = 0 then Unix.symlink !Io_page.file (Filename.concat (env "GVP_SHM") (string_of_int r))
    end
  end

  module Xs = struct
    let make () = Lwt.return_unit
    let immediate () f = f ()
    let read () (_ : string) = Lwt.return (env "GVP_DOMID")
  end

  module Lifecycle = struct
    let await_shutdown_request () : unit Lwt.t = fst (Lwt.wait ())
  end
end

module Mirage_mtime = struct
  let elapsed_ns () = Int64.of_float (Unix.gettimeofday () *. 1e9)
end

module Mirage_sleep = struct
  let ns n = Lwt_unix.sleep (Int64.to_float n /. 1e9)
end

module Vchan = struct
  module Port = struct
    let of_string s : (string, [ `Msg of string ]) result = Ok s
  end
end

let read_some fd =
  let b = Bytes.create 65536 in
  Lwt.catch (fun () -> Lwt_unix.read fd b 0 65536) (fun _ -> Lwt.return 0) >|= Bytes.sub_string b 0

let write_all fd s =
  let rec go i =
    if i = String.length s then Lwt.return true else Lwt_unix.write_string fd s i (String.length s - i) >>= fun n -> go (i + n)
  in
  Lwt.catch (fun () -> go 0) (fun _ -> Lwt.return false)

module Vchan_xen = struct
  let server ~domid ~port ~read_size:_ ~write_size:_ () =
    let path = Printf.sprintf "%s/vchan.%s.%d.%s.sock" (env "VCHAN_SOCKET_DIR") (env "GVP_DOMID") domid port in
    if Sys.file_exists path then Sys.remove path;
    let s = Lwt_unix.socket PF_UNIX SOCK_STREAM 0 in
    Lwt_unix.bind s (ADDR_UNIX path) >>= fun () ->
    Lwt_unix.listen s 1;
    Lwt_unix.accept s >>= fun (fd, _) -> Lwt_unix.close s >|= fun () -> fd

  let read fd = read_some fd >|= fun s -> if s = "" then Ok `Eof else Ok (`Data (Cstruct.of_string s))
  let write fd c = write_all fd (Cstruct.to_string c) >|= fun ok -> if ok then Ok () else Error `Closed
  let close = Lwt_unix.close
end

module Qubes = struct
  module RExec = struct
    module Flow = struct
      type t = unit

      let read () : [ `Ok of string | `Eof ] Lwt.t = fst (Lwt.wait ())
      let write () (_ : string) = Lwt.return_unit
      let ewritef () fmt = Printf.ksprintf (fun s -> prerr_endline s; Lwt.return_unit) fmt
    end

    module Client_flow = struct
      type t = Lwt_unix.file_descr

      let peer _ = 1
      let write fd s = write_all fd s >|= fun ok -> if ok then `Ok () else `Eof
      let read fd : [ `Stdout of string | `Stderr of string | `Eof | `Exit_code of int32 ] Lwt.t = read_some fd >|= fun s -> if s = "" then `Eof else `Stdout s
    end

    let connect ~domid:_ () = Lwt.return_unit

    (* the menu entry *)
    let listen () ~handler () = handler ~user:"user" ("QUBESRPC qubes.StartApp+" ^ env "GVP_APP" ^ " dom0") () >|= fun (code : int) -> Printf.printf "the call ended: %d\n%!" code

    (* gvp.Display is the only service that answers *)
    let qrexec () ~vm:_ ~service client =
      Printf.printf "call: %s\n%!" service;
      Lwt.async (fun () ->
          let s = Lwt_unix.socket PF_UNIX SOCK_STREAM 0 in
          if service <> "gvp.Display" then client `Permission_denied
          else
            Lwt.try_bind
              (fun () -> Lwt_unix.connect s (ADDR_UNIX (env "GVP_BRIDGE")))
              (fun () -> client (`Ok s))
              (fun e -> client (`Error (Printexc.to_string e))));
      Lwt.return `Ok
  end

  module DB = struct
    let connect ~domid:_ () = Lwt.return_unit
    let read () (_ : string) = try Some (In_channel.with_open_bin (env "GVP_LAYOUT") In_channel.input_all) with Sys_error _ -> None
    let bindings () = read () ""
    let rec after () old = if bindings () <> old then Lwt.return (bindings ()) else Lwt_unix.sleep 0.1 >>= fun () -> after () old
  end
end
