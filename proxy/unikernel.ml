(* gvp-proxy: gives one sandboxed browser of the backend qube a window that
   belongs to a qube of its own.

   The pages of the picture are this unikernel's. It lends them to dom0 for
   reading and to the backend qube for writing, and never looks into them. Of
   what the backend says, only the messages in [from_bridge] pass, each
   checked and written anew: dom0 never reads a byte the backend chose
   without that. Used once: when the browser is gone, so is this qube. *)

open Lwt.Infix
open Wire
module Export = Xen_os.Xen.Export
module Gntref = Xen_os.Xen.Gntref

let src = Logs.Src.create "gvp" ~doc:"display proxy"

module Log = (val Logs.src_log src : Logs.LOG)

let service = "gvp.Display"
let bridge_protocol = 1

(* 1.8; dom0's daemon takes the lower one of this and its own *)
let gui_protocol = 0x1_0008
let gui_port = Result.get_ok (Vchan.Port.of_string "6000")
let max_width = 7680
let max_height = 4320
let min_width = 200
let min_height = 100

(* ---- the picture ---- *)

type picture = { width : int; height : int; for_dom0 : int list; for_backend : int list }

let grant ~domid ~writable pages =
  Export.get_n (List.length pages) >|= fun refs ->
  List.iter2 (fun r p -> Export.grant_access ~domid ~writable r p) refs pages;
  List.map (fun r -> Int32.to_int (Gntref.to_int32 r)) refs

let picture ~backend width height =
  let n = ((width * height * 4) + 4095) / 4096 in
  if Export.num_free_grants () < 2 * n then
    violation "%dx%d needs %d grants, there are %d" width height (2 * n) (Export.num_free_grants ());
  let pages = Io_page.to_pages (Io_page.get n) in
  List.iter (fun p -> Cstruct.memset (Io_page.to_cstruct p) 0) pages;
  grant ~domid:0 ~writable:false pages >>= fun for_dom0 ->
  grant ~domid:backend ~writable:true pages >|= fun for_backend -> { width; height; for_dom0; for_backend }

(* ---- the two sides ---- *)

type gui = { write : string -> unit Lwt.t; screen : int * int }

type t = {
  picture : picture;
  to_bridge : string -> unit Lwt.t;
  mutable gui : gui option;  (** dom0's GUI daemon, once it is there *)
  mutable shown : bool;  (** it knows the window *)
  mutable x : int;
  mutable y : int;
  mutable size : (int * int) option;
  mutable title : string;
  mutable cursor : int;
  mutable paste_asked : bool;
}

let to_gui t ty body =
  match t.gui with
  | None -> Lwt.return_unit
  | Some g -> Lwt.catch (fun () -> g.write (message ty body)) (function Closed -> Lwt.return_unit | e -> Lwt.reraise e)

let show t (w, h) =
  match t.gui with
  | None -> Lwt.return_unit
  | Some { screen = sw, sh; _ } ->
      t.x <- max 0 ((sw - w) / 2);
      t.y <- max 0 ((sh - h) / 2);
      t.shown <- true;
      let p = t.picture in
      let all =
        [
          (create, words [ t.x; t.y; w; h; 0; 0 ]);
          (wmclass, field 64 "tor-browser" ^ field 64 "Navigator");
          (wmname, field 128 t.title);
          (* PMinSize *)
          (window_hints, words [ 16; min_width; min_height; 0; 0; 0; 0; 0; 0 ]);
          (* The whole picture whatever the window's size: dom0 shows its
             upper left part, and resizing needs no new grants. *)
          (window_dump, words (0 :: p.width :: p.height :: 24 :: p.for_dom0));
          (map, words [ 0; 0 ]);
          (cursor, words [ t.cursor ]);
          (shmimage, words [ 0; 0; w; h ]);
        ]
      in
      Lwt_list.iter_s (fun (ty, body) -> to_gui t ty body) all

(* ---- backend -> dom0 ---- *)

let from_bridge ty =
  if ty = shmimage then Some 16
  else if ty = configure then Some 20
  else if ty = wmname then Some 128
  else if ty = cursor then Some 4
  else if ty = window_flags then Some 8
  else if ty = clipboard_data then Some max_clipboard
  else None

let exact ty body n = if String.length body <> n then violation "message %d has %d bytes instead of %d" ty (String.length body) n

let bridge_message t (ty, body) =
  let exact = exact ty body in
  if ty = shmimage then (
    exact 16;
    match t.size with
    | Some (w, h) when t.shown ->
        let x0 = max 0 (i32 body 0) and y0 = max 0 (i32 body 1) in
        let x1 = min w (i32 body 0 + u32 body 2) and y1 = min h (i32 body 1 + u32 body 3) in
        if x1 > x0 && y1 > y0 then to_gui t shmimage (words [ x0; y0; x1 - x0; y1 - y0 ]) else Lwt.return_unit
    | _ -> Lwt.return_unit)
  else if ty = configure then (
    exact 20;
    let w = u32 body 2 and h = u32 body 3 in
    if w < 1 || h < 1 || w > t.picture.width || h > t.picture.height then violation "window size %dx%d" w h;
    t.size <- Some (w, h);
    if not t.shown then show t (w, h)
    else
      (* The answer to a CONFIGURE of dom0's daemon repeats its position;
         the browser itself has no say in that. *)
      let x, y = if u32 body 4 = 1 then (t.x, t.y) else (i32 body 0, i32 body 1) in
      to_gui t configure (words [ x; y; w; h; 0 ]))
  else if ty = wmname then (
    exact 128;
    let s = match String.index_opt body '\000' with Some i -> String.sub body 0 i | None -> String.sub body 0 127 in
    t.title <- String.map (fun c -> if c < ' ' || c = '\127' then ' ' else c) s;
    if t.shown then to_gui t wmname (field 128 t.title) else Lwt.return_unit)
  else if ty = cursor then (
    exact 4;
    let c = u32 body 0 in
    t.cursor <- (if c >= 0x100 && c < 0x19a then c else 0);
    if t.shown then to_gui t cursor (words [ t.cursor ]) else Lwt.return_unit)
  else if ty = window_flags then (
    exact 8;
    let set = u32 body 0 land 7 in
    let unset = u32 body 1 land 3 land lnot set in
    if t.shown then to_gui t window_flags (words [ set; unset ]) else Lwt.return_unit)
  else if t.paste_asked then (
    (* clipboard: only what the user asked for in dom0, once *)
    t.paste_asked <- false;
    to_gui t clipboard_data body)
  else Lwt.return_unit

let rec serve_bridge t reader = Reader.message reader ~allowed:from_bridge >>= bridge_message t >>= fun () -> serve_bridge t reader

(* ---- dom0 -> backend ---- *)

(* dom0's daemon is trusted; the limit only keeps a mistake from eating all memory. *)
let from_gui _ = Some 262_144

let forwarded = [ keypress; button; motion; crossing; focus; close; keymap_notify; window_flags; clipboard_data ]

let gui_message t (ty, body) =
  if ty = configure then (
    t.x <- i32 body 0;
    t.y <- i32 body 1;
    let w = min (u32 body 2) t.picture.width and h = min (u32 body 3) t.picture.height in
    t.to_bridge (message configure (words [ t.x; t.y; max 1 w; max 1 h; 0 ])))
  else if ty = clipboard_req then (
    t.paste_asked <- true;
    t.to_bridge (message ty ""))
  else if ty = clipboard_data && String.length body > max_clipboard then Lwt.return_unit
  else if List.mem ty forwarded then t.to_bridge (message ty body)
  else Lwt.return_unit

let vchan_reader flow =
  Reader.create (fun () ->
      Vchan_xen.read flow >|= function Ok (`Data d) -> Some (Cstruct.to_string d) | Ok `Eof | Error _ -> None)

let vchan_write flow s = Vchan_xen.write flow (Cstruct.of_string s) >>= function Ok () -> Lwt.return_unit | Error _ -> Lwt.fail Closed

(* Serves dom0's GUI daemon, one connection after the other: when it is
   restarted, the window comes back. *)
let rec serve_gui t ~layout =
  Vchan_xen.server ~domid:0 ~port:gui_port ~read_size:4096 ~write_size:4096 () >>= fun flow ->
  Log.info (fun f -> f "GUI daemon is here");
  let lock = Lwt_mutex.create () in
  let write s = Lwt_mutex.with_lock lock (fun () -> vchan_write flow s) in
  let session () =
    write (words [ gui_protocol ]) >>= fun () ->
    let reader = vchan_reader flow in
    Reader.exactly reader 4 >>= fun version ->
    Reader.exactly reader 16 >>= fun xconf ->
    Log.info (fun f -> f "protocol %#x, screen %dx%d" (u32 version 0) (u32 xconf 0) (u32 xconf 1));
    t.gui <- Some { write; screen = (u32 xconf 0, u32 xconf 1) };
    (* This is the moment the browser is handed out. The backend answers
       with the window's size, and the window is made from that. *)
    t.to_bridge (message activate (layout ())) >>= fun () ->
    let rec loop () = Reader.message reader ~allowed:from_gui >>= gui_message t >>= loop in
    loop ()
  in
  Lwt.catch session (function Closed -> Lwt.return_unit | e -> Lwt.reraise e) >>= fun () ->
  Log.info (fun f -> f "GUI daemon is gone");
  t.gui <- None;
  t.shown <- false;
  Vchan_xen.close flow >>= fun () -> serve_gui t ~layout

(* ---- start ---- *)

(* The backend qube runs the service; dom0's policy decides which one it is,
   and its domain id comes from dom0 as well. *)
let call_backend qrexec =
  let result, wake = Lwt.wait () in
  let client = function
    | `Ok flow ->
        Lwt.wakeup wake (Ok flow);
        Lwt.return_unit
    | `Permission_denied ->
        Lwt.wakeup wake (Error "refused by policy");
        Lwt.return_unit
    | `Closed ->
        Lwt.wakeup wake (Error "closed");
        Lwt.return_unit
    | `Error e ->
        Lwt.wakeup wake (Error e);
        Lwt.return_unit
  in
  Qubes.RExec.qrexec qrexec ~vm:"@default" ~service client >>= function `Ok -> result | `Closed -> Lwt.return (Error "no qrexec")

let bridge_reader flow =
  let rec more () =
    Qubes.RExec.Client_flow.read flow >>= function
    | `Stdout "" | `Stderr _ -> more ()
    | `Stdout s -> Lwt.return (Some s)
    | `Eof | `Exit_code _ -> Lwt.return None
  in
  Reader.create more

let run () =
  Qubes.RExec.connect ~domid:0 () >>= fun qrexec ->
  Lwt.async (fun () -> Qubes.RExec.listen qrexec ());
  Qubes.DB.connect ~domid:0 () >>= fun db ->
  let layout () = Option.value ~default:"" (Qubes.DB.read db "/keyboard-layout") in
  call_backend qrexec >>= function
  | Error e ->
      Log.err (fun f -> f "%s: %s" service e);
      Lwt.return_unit
  | Ok flow ->
      let backend = Qubes.RExec.Client_flow.peer flow in
      let reader = bridge_reader flow in
      let lock = Lwt_mutex.create () in
      let to_bridge s =
        Lwt_mutex.with_lock lock (fun () ->
            Qubes.RExec.Client_flow.write flow s >>= function `Ok () -> Lwt.return_unit | `Eof -> Lwt.fail Closed)
      in
      Reader.message reader ~allowed:(fun ty -> if ty = hello then Some 12 else None) >>= fun (ty, body) ->
      exact ty body 12;
      let version = u32 body 0 and w = u32 body 1 and h = u32 body 2 in
      if version <> bridge_protocol then violation "bridge speaks version %d" version;
      if w < min_width || h < min_height || w > max_width || h > max_height then violation "picture of %dx%d" w h;
      picture ~backend w h >>= fun picture ->
      Xen_os.Xs.make () >>= fun xs ->
      Xen_os.Xs.(immediate xs (fun h -> read h "domid")) >>= fun self ->
      to_bridge (message grants (words (int_of_string self :: picture.for_backend))) >>= fun () ->
      Log.info (fun f -> f "ready: %dx%d for domain %d" w h backend);
      let t =
        { picture; to_bridge; gui = None; shown = false; x = 0; y = 0; size = None; title = "Tor Browser"; cursor = 0; paste_asked = false }
      in
      (* A changed layout is passed on, but only to a browser in use. *)
      let rec watch_layout old bindings =
        Qubes.DB.after db bindings >>= fun bindings ->
        let l = layout () in
        (if l <> old && t.gui <> None then to_bridge (message activate l) else Lwt.return_unit) >>= fun () -> watch_layout l bindings
      in
      Lwt.finalize
        (fun () -> Lwt.pick [ serve_bridge t reader; serve_gui t ~layout; watch_layout (layout ()) (Qubes.DB.bindings db) ])
        (fun () -> if t.shown then to_gui t destroy "" else Lwt.return_unit)

let start () =
  let stop = Xen_os.Lifecycle.await_shutdown_request () >|= fun _ -> () in
  let work =
    Lwt.catch run (function
      | Closed ->
          Log.info (fun f -> f "over");
          Lwt.return_unit
      | Violation s ->
          Log.err (fun f -> f "backend broke the protocol: %s" s);
          Lwt.return_unit
      | e ->
          Log.err (fun f -> f "%s" (Printexc.to_string e));
          Lwt.return_unit)
  in
  Lwt.pick [ stop; work ]
