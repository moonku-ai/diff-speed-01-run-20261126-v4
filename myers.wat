;; diff-speed v4 — WASM Myers line diff (SIMD128), written from scratch.
;; Spec: makefun-diff 1.0.0 (kit baselines/makefun-diff/vendor/makefun-diff/index.js).
;; Pipeline per case: JSON string -> split lines (SIMD '\n' scan) -> intern lines
;; (FNV-1a over 8-byte words, open addressing) -> common prefix/suffix trim ->
;; greedy Myers forward (i32x4 SIMD, 4 diagonals/step) with compact V-history ->
;; scalar backtrack -> patch format. Batch path parses cases.json in WASM
;; (zero-copy JSON) and writes answers.json bytes directly.
;;
;; Memory layout (bytes):
;;   0..16M        input JSON bytes
;;   16M..32M      output answers.json bytes
;;   32M..34M      decoded old text      34M..36M  decoded new text
;;   36M..36.5M    old line table        36.5M..37M new line table  (ptr,len) pairs
;;   37M..37.25M   old line ids          37.25M..37.5M new line ids (i32)
;;   38M..40M      intern table, 65536 slots x 32B (hash i64, ptr, len, id)
;;   40M..41M      V buffer 0            41M..42M  V buffer 1
;;   42M..96M      V history (compact rows, i32 slots)
;;   96M..100M     single-case patch output
;;   100M..101M    backtrack runs (kind,count)   101M..102M forward runs
;;   102M..103M    change records (o,p,dels,ins)
;;   126M          literals
(module
  (memory (export "memory") 2048 4096)

  ;; ---- region bases ----
  (global $IN i32 (i32.const 0))
  (global $OUT i32 (i32.const 16777216))
  (global $TEXT_OLD i32 (i32.const 33554432))
  (global $TEXT_NEW i32 (i32.const 35651584))
  (global $LINES_OLD i32 (i32.const 37748736))
  (global $LINES_NEW i32 (i32.const 38273024))
  (global $IDS_OLD i32 (i32.const 38797312))
  (global $IDS_NEW i32 (i32.const 39059456))
  (global $INTERN i32 (i32.const 39845888))
  (global $VBUF0 i32 (i32.const 41943040))
  (global $VBUF1 i32 (i32.const 42991616))
  (global $HIST i32 (i32.const 44040192))
  (global $PATCH i32 (i32.const 100663296))
  (global $RUNS i32 (i32.const 104857600))
  (global $FRUNS i32 (i32.const 104988672))
  (global $CHANGES i32 (i32.const 105906176))
  (global $TMP i32 (i32.const 106954752))

  ;; ---- mutable case state ----
  (global $gOldLen (mut i32) (i32.const 0))
  (global $gNewLen (mut i32) (i32.const 0))
  (global $gStrLen (mut i32) (i32.const 0))
  (global $gNLines (mut i32) (i32.const 0))
  (global $gMLines (mut i32) (i32.const 0))
  (global $gPrefix (mut i32) (i32.const 0))
  (global $gSuffix (mut i32) (i32.const 0))
  (global $gMidN (mut i32) (i32.const 0))
  (global $gMidM (mut i32) (i32.const 0))
  (global $gABase (mut i32) (i32.const 0))
  (global $gBBase (mut i32) (i32.const 0))
  (global $gNextId (mut i32) (i32.const 0))
  (global $gD (mut i32) (i32.const 0))
  (global $gInLen (mut i32) (i32.const 0))
  (global $gKFinal (mut i32) (i32.const 0))
  (global $gVPrev (mut i32) (i32.const 41943040))
  (global $gVCurr (mut i32) (i32.const 42991616))
  (global $gPatchCur (mut i32) (i32.const 0))
  (global $gOutCur (mut i32) (i32.const 0))
  (global $gRunCount (mut i32) (i32.const 0))
  (global $gFRunCount (mut i32) (i32.const 0))
  (global $gChangeCount (mut i32) (i32.const 0))
  (global $gHunks (mut i32) (i32.const 0))
  (global $gDeleted (mut i32) (i32.const 0))
  (global $gInserted (mut i32) (i32.const 0))

  ;; literals at fixed absolute addresses (one data segment each, no padding math).
  (data (i32.const 132120576) "\"old\"")
  (data (i32.const 132120584) "\"new\"")
  (data (i32.const 132120592) "\"id\"")
  (data (i32.const 132120600) "\"input\"")
  (data (i32.const 132120608) "makefun-diff/1 old=")
  (data (i32.const 132120640) " new=")
  (data (i32.const 132120648) " hunks=")
  (data (i32.const 132120656) " deleted=")
  (data (i32.const 132120672) " inserted=")
  (data (i32.const 132120688) "@ ")
  (data (i32.const 132120696) "%\n")
  (data (i32.const 132120704) "0123456789abcdef")
  (global $L_OLD i32 (i32.const 132120576))
  (global $L_NEW i32 (i32.const 132120584))
  (global $L_ID i32 (i32.const 132120592))
  (global $L_INPUT i32 (i32.const 132120600))
  (global $L_HDR i32 (i32.const 132120608))
  (global $L_NEW2 i32 (i32.const 132120640))
  (global $L_HUNKS i32 (i32.const 132120648))
  (global $L_DEL i32 (i32.const 132120656))
  (global $L_INS i32 (i32.const 132120672))
  (global $L_AT i32 (i32.const 132120688))
  (global $L_PCT i32 (i32.const 132120696))
  (global $L_HEX i32 (i32.const 132120704))

  ;; ---- small helpers ----

  ;; skip JSON whitespace (space, tab, LF, CR); returns new pos.
  (func $skipWs (param $p i32) (result i32)
    (local $b i32)
    (loop $l
      (local.set $b (i32.load8_u (local.get $p)))
      (if (i32.or (i32.or (i32.eq (local.get $b) (i32.const 32)) (i32.eq (local.get $b) (i32.const 9)))
                  (i32.or (i32.eq (local.get $b) (i32.const 10)) (i32.eq (local.get $b) (i32.const 13))))
        (then (local.set $p (i32.add (local.get $p) (i32.const 1))) (br $l)))
    )
    (local.get $p)
  )

  ;; expect one byte; trap on mismatch. Returns pos+1.
  (func $expect (param $p i32) (param $b i32) (result i32)
    (if (i32.ne (i32.load8_u (local.get $p)) (local.get $b)) (then (unreachable)))
    (i32.add (local.get $p) (i32.const 1))
  )

  ;; expect literal bytes at absolute address $lit, length $len; trap on mismatch. Returns pos+len.
  (func $expectLit (param $p i32) (param $lit i32) (param $len i32) (result i32)
    (local $i i32)
    (local.set $i (i32.const 0))
    (block $done
      (loop $l
        (br_if $done (i32.ge_u (local.get $i) (local.get $len)))
        (if (i32.ne (i32.load8_u (i32.add (local.get $p) (local.get $i)))
                    (i32.load8_u (i32.add (local.get $lit) (local.get $i))))
          (then (unreachable)))
        (local.set $i (i32.add (local.get $i) (i32.const 1)))
        (br $l)
      )
    )
    (i32.add (local.get $p) (local.get $len))
  )

  ;; hex digit value; trap on non-hex.
  (func $hexVal (param $b i32) (result i32)
    (if (i32.and (i32.ge_u (local.get $b) (i32.const 48)) (i32.le_u (local.get $b) (i32.const 57)))
      (then (return (i32.sub (local.get $b) (i32.const 48)))))
    (if (i32.and (i32.ge_u (local.get $b) (i32.const 97)) (i32.le_u (local.get $b) (i32.const 102)))
      (then (return (i32.sub (local.get $b) (i32.const 87)))))
    (if (i32.and (i32.ge_u (local.get $b) (i32.const 65)) (i32.le_u (local.get $b) (i32.const 70)))
      (then (return (i32.sub (local.get $b) (i32.const 55)))))
    (unreachable)
  )

  ;; 4 hex digits at $p -> code point.
  (func $hex4 (param $p i32) (result i32)
    (i32.or
      (i32.or
        (i32.shl (call $hexVal (i32.load8_u (local.get $p))) (i32.const 12))
        (i32.shl (call $hexVal (i32.load8_u (i32.add (local.get $p) (i32.const 1)))) (i32.const 8)))
      (i32.or
        (i32.shl (call $hexVal (i32.load8_u (i32.add (local.get $p) (i32.const 2)))) (i32.const 4))
        (call $hexVal (i32.load8_u (i32.add (local.get $p) (i32.const 3))))))
  )

  ;; byte equality of two ranges; 1 if equal.
  (func $bytesEq (param $p1 i32) (param $p2 i32) (param $len i32) (result i32)
    (local $i i32)
    (local.set $i (i32.const 0))
    (block $eq
      (block $ne
        (block $l16end
          (loop $l16
            (br_if $l16end (i32.gt_u (i32.add (local.get $i) (i32.const 16)) (local.get $len)))
            (br_if $ne (i32.ne
              (i8x16.bitmask (i8x16.eq (v128.load (i32.add (local.get $p1) (local.get $i)))
                                       (v128.load (i32.add (local.get $p2) (local.get $i)))))
              (i32.const 65535)))
            (local.set $i (i32.add (local.get $i) (i32.const 16)))
            (br $l16)))
        (loop $l
          (br_if $eq (i32.ge_u (local.get $i) (local.get $len)))
          (br_if $ne (i32.ne (i32.load8_u (i32.add (local.get $p1) (local.get $i)))
                              (i32.load8_u (i32.add (local.get $p2) (local.get $i)))))
          (local.set $i (i32.add (local.get $i) (i32.const 1)))
          (br $l)
        )
        (br $eq)
      )
      (return (i32.const 0))
    )
    (i32.const 1)
  )

  ;; write unsigned decimal of $v at $dst; returns bytes written.
  (func $itoa (param $v i32) (param $dst i32) (result i32)
    (local $n i32) (local $i i32) (local $j i32) (local $t i32)
    (local.set $n (local.get $v))
    (local.set $i (i32.const 0))
    (if (i32.eqz (local.get $n))
      (then (i32.store8 (local.get $dst) (i32.const 48)) (return (i32.const 1))))
    (block $done
      (loop $l
        (br_if $done (i32.eqz (local.get $n)))
        (i32.store8 (i32.add (local.get $dst) (local.get $i))
                    (i32.add (i32.rem_u (local.get $n) (i32.const 10)) (i32.const 48)))
        (local.set $n (i32.div_u (local.get $n) (i32.const 10)))
        (local.set $i (i32.add (local.get $i) (i32.const 1)))
        (br $l)
      )
    )
    ;; reverse digits in place
    (local.set $j (i32.const 0))
    (block $rdone
      (loop $rl
        (br_if $rdone (i32.ge_u (local.get $j) (i32.div_u (local.get $i) (i32.const 2))))
        (local.set $t (i32.load8_u (i32.add (local.get $dst) (local.get $j))))
        (i32.store8 (i32.add (local.get $dst) (local.get $j))
                    (i32.load8_u (i32.add (local.get $dst)
                                          (i32.sub (i32.sub (local.get $i) (i32.const 1)) (local.get $j)))))
        (i32.store8 (i32.add (local.get $dst)
                             (i32.sub (i32.sub (local.get $i) (i32.const 1)) (local.get $j)))
                    (local.get $t))
        (local.set $j (i32.add (local.get $j) (i32.const 1)))
        (br $rl)
      )
    )
    (local.get $i)
  )

  ;; copy $len literal bytes from absolute address $lit to $dst; returns $dst+$len.
  (func $copyLit (param $dst i32) (param $lit i32) (param $len i32) (result i32)
    (memory.copy (local.get $dst) (local.get $lit) (local.get $len))
    (i32.add (local.get $dst) (local.get $len))
  )

  ;; ---- JSON string parsing ----
  ;; Parse a JSON string starting at $p ('"'). Decode into $dst (UTF-8).
  ;; Sets $gStrLen; returns pos just past the closing quote.
  (func $parseString (param $p i32) (param $dst i32) (result i32)
    (local $b i32) (local $e i32) (local $cp i32) (local $cp2 i32) (local $d i32)
    (local $chunk v128) (local $mask i32)
    (local.set $p (call $expect (local.get $p) (i32.const 34)))
    (local.set $d (local.get $dst))
    (block $done
      (loop $l
        ;; bulk path: 16 plain bytes at once when no '"' and no '\' ahead.
        (if (i32.ge_u (i32.sub (global.get $gInLen) (local.get $p)) (i32.const 16))
          (then
            (local.set $chunk (v128.load (local.get $p)))
            (local.set $mask (i32.or
              (i8x16.bitmask (i8x16.eq (local.get $chunk) (i8x16.splat (i32.const 34))))
              (i8x16.bitmask (i8x16.eq (local.get $chunk) (i8x16.splat (i32.const 92))))))
            (if (i32.eqz (local.get $mask))
              (then
                (v128.store (local.get $d) (local.get $chunk))
                (local.set $p (i32.add (local.get $p) (i32.const 16)))
                (local.set $d (i32.add (local.get $d) (i32.const 16)))
                (br $l)))))
        (local.set $b (i32.load8_u (local.get $p)))
        (br_if $done (i32.eq (local.get $b) (i32.const 34)))
        (if (i32.eq (local.get $b) (i32.const 92))
          (then
            (local.set $p (i32.add (local.get $p) (i32.const 1)))
            (local.set $e (i32.load8_u (local.get $p)))
            (local.set $p (i32.add (local.get $p) (i32.const 1)))
            (if (i32.eq (local.get $e) (i32.const 110)) ;; n
              (then (i32.store8 (local.get $d) (i32.const 10)) (local.set $d (i32.add (local.get $d) (i32.const 1)))))
            (if (i32.eq (local.get $e) (i32.const 114)) ;; r
              (then (i32.store8 (local.get $d) (i32.const 13)) (local.set $d (i32.add (local.get $d) (i32.const 1)))))
            (if (i32.eq (local.get $e) (i32.const 116)) ;; t
              (then (i32.store8 (local.get $d) (i32.const 9)) (local.set $d (i32.add (local.get $d) (i32.const 1)))))
            (if (i32.eq (local.get $e) (i32.const 98)) ;; b
              (then (i32.store8 (local.get $d) (i32.const 8)) (local.set $d (i32.add (local.get $d) (i32.const 1)))))
            (if (i32.eq (local.get $e) (i32.const 102)) ;; f
              (then (i32.store8 (local.get $d) (i32.const 12)) (local.set $d (i32.add (local.get $d) (i32.const 1)))))
            (if (i32.eq (local.get $e) (i32.const 34)) ;; "
              (then (i32.store8 (local.get $d) (i32.const 34)) (local.set $d (i32.add (local.get $d) (i32.const 1)))))
            (if (i32.eq (local.get $e) (i32.const 92)) ;; backslash
              (then (i32.store8 (local.get $d) (i32.const 92)) (local.set $d (i32.add (local.get $d) (i32.const 1)))))
            (if (i32.eq (local.get $e) (i32.const 47)) ;; /
              (then (i32.store8 (local.get $d) (i32.const 47)) (local.set $d (i32.add (local.get $d) (i32.const 1)))))
            (if (i32.eq (local.get $e) (i32.const 117)) ;; uXXXX
              (then
                (local.set $cp (call $hex4 (local.get $p)))
                (local.set $p (i32.add (local.get $p) (i32.const 4)))
                (if (i32.and (i32.ge_u (local.get $cp) (i32.const 55296)) (i32.le_u (local.get $cp) (i32.const 56319)))
                  (then ;; high surrogate: expect \uXXXX low
                    (if (i32.and (i32.eq (i32.load8_u (local.get $p)) (i32.const 92))
                                 (i32.eq (i32.load8_u (i32.add (local.get $p) (i32.const 1))) (i32.const 117)))
                      (then
                        (local.set $cp2 (call $hex4 (i32.add (local.get $p) (i32.const 2))))
                        (local.set $p (i32.add (local.get $p) (i32.const 6)))
                        (if (i32.and (i32.ge_u (local.get $cp2) (i32.const 56320)) (i32.le_u (local.get $cp2) (i32.const 57343)))
                          (then (local.set $cp (i32.add (i32.add (i32.const 65536)
                                                                  (i32.shl (i32.sub (local.get $cp) (i32.const 55296)) (i32.const 10)))
                                                         (i32.sub (local.get $cp2) (i32.const 56320)))))
                          (else (local.set $cp (i32.const 65533)))))
                      (else (local.set $cp (i32.const 65533))))))
                (if (i32.and (i32.ge_u (local.get $cp) (i32.const 56320)) (i32.le_u (local.get $cp) (i32.const 57343)))
                  (then (local.set $cp (i32.const 65533)))) ;; lone low surrogate
                ;; encode $cp as UTF-8
                (if (i32.lt_u (local.get $cp) (i32.const 128))
                  (then (i32.store8 (local.get $d) (local.get $cp)) (local.set $d (i32.add (local.get $d) (i32.const 1)))))
                (if (i32.and (i32.ge_u (local.get $cp) (i32.const 128)) (i32.lt_u (local.get $cp) (i32.const 2048)))
                  (then
                    (i32.store8 (local.get $d) (i32.or (i32.const 192) (i32.shr_u (local.get $cp) (i32.const 6))))
                    (i32.store8 (i32.add (local.get $d) (i32.const 1)) (i32.or (i32.const 128) (i32.and (local.get $cp) (i32.const 63))))
                    (local.set $d (i32.add (local.get $d) (i32.const 2)))))
                (if (i32.and (i32.ge_u (local.get $cp) (i32.const 2048)) (i32.lt_u (local.get $cp) (i32.const 65536)))
                  (then
                    (i32.store8 (local.get $d) (i32.or (i32.const 224) (i32.shr_u (local.get $cp) (i32.const 12))))
                    (i32.store8 (i32.add (local.get $d) (i32.const 1)) (i32.or (i32.const 128) (i32.and (i32.shr_u (local.get $cp) (i32.const 6)) (i32.const 63))))
                    (i32.store8 (i32.add (local.get $d) (i32.const 2)) (i32.or (i32.const 128) (i32.and (local.get $cp) (i32.const 63))))
                    (local.set $d (i32.add (local.get $d) (i32.const 3)))))
                (if (i32.ge_u (local.get $cp) (i32.const 65536))
                  (then
                    (i32.store8 (local.get $d) (i32.or (i32.const 240) (i32.shr_u (local.get $cp) (i32.const 18))))
                    (i32.store8 (i32.add (local.get $d) (i32.const 1)) (i32.or (i32.const 128) (i32.and (i32.shr_u (local.get $cp) (i32.const 12)) (i32.const 63))))
                    (i32.store8 (i32.add (local.get $d) (i32.const 2)) (i32.or (i32.const 128) (i32.and (i32.shr_u (local.get $cp) (i32.const 6)) (i32.const 63))))
                    (i32.store8 (i32.add (local.get $d) (i32.const 3)) (i32.or (i32.const 128) (i32.and (local.get $cp) (i32.const 63))))
                    (local.set $d (i32.add (local.get $d) (i32.const 4)))))))
            (br $l))
          (else
            (i32.store8 (local.get $d) (local.get $b))
            (local.set $d (i32.add (local.get $d) (i32.const 1)))
            (local.set $p (i32.add (local.get $p) (i32.const 1)))
            (br $l)))
      )
    )
    (global.set $gStrLen (i32.sub (local.get $d) (local.get $dst)))
    (i32.add (local.get $p) (i32.const 1)) ;; past closing quote
  )

  ;; ---- line interning (FNV-1a, 8-byte words) ----
  ;; Intern the line at [$ptr, $ptr+$len); returns its dense id.
  (func $intern (param $ptr i32) (param $len i32) (result i32)
    (local $h i64) (local $i i32) (local $n8 i32) (local $idx i32) (local $slot i32) (local $sid i32)
    (local.set $h (i64.const -3750763034362895579)) ;; FNV-1a 64 offset basis
    (local.set $n8 (i32.shr_u (local.get $len) (i32.const 3)))
    (local.set $i (i32.const 0))
    (block $w8done
      (loop $w8
        (br_if $w8done (i32.ge_u (local.get $i) (local.get $n8)))
        (local.set $h (i64.xor (local.get $h) (i64.load (i32.add (local.get $ptr) (i32.shl (local.get $i) (i32.const 3))))))
        (local.set $h (i64.mul (local.get $h) (i64.const 1099511628211)))
        (local.set $i (i32.add (local.get $i) (i32.const 1)))
        (br $w8)
      )
    )
    (local.set $i (i32.shl (local.get $n8) (i32.const 3)))
    (block $tdone
      (loop $tl
        (br_if $tdone (i32.ge_u (local.get $i) (local.get $len)))
        (local.set $h (i64.xor (local.get $h) (i64.extend_i32_u (i32.load8_u (i32.add (local.get $ptr) (local.get $i))))))
        (local.set $h (i64.mul (local.get $h) (i64.const 1099511628211)))
        (local.set $i (i32.add (local.get $i) (i32.const 1)))
        (br $tl)
      )
    )
    (local.set $idx (i32.and (i32.wrap_i64 (local.get $h)) (i32.const 65535)))
    (loop $probe
      (local.set $slot (i32.add (global.get $INTERN) (i32.shl (local.get $idx) (i32.const 5))))
      (local.set $sid (i32.load (i32.add (local.get $slot) (i32.const 16))))
      (if (i32.eq (local.get $sid) (i32.const -1))
        (then ;; empty slot: insert
          (i64.store (local.get $slot) (local.get $h))
          (i32.store (i32.add (local.get $slot) (i32.const 8)) (local.get $ptr))
          (i32.store (i32.add (local.get $slot) (i32.const 12)) (local.get $len))
          (local.set $sid (global.get $gNextId))
          (i32.store (i32.add (local.get $slot) (i32.const 16)) (local.get $sid))
          (global.set $gNextId (i32.add (global.get $gNextId) (i32.const 1)))
          (return (local.get $sid))
        ))
      (if (i32.and (i32.and (i64.eq (i64.load (local.get $slot)) (local.get $h))
                            (i32.eq (i32.load (i32.add (local.get $slot) (i32.const 12))) (local.get $len)))
                   (call $bytesEq (i32.load (i32.add (local.get $slot) (i32.const 8))) (local.get $ptr) (local.get $len)))
        (then (return (local.get $sid))))
      (local.set $idx (i32.and (i32.add (local.get $idx) (i32.const 1)) (i32.const 65535)))
      (br $probe)
    )
    (unreachable)
  )

  ;; ---- split + intern (SIMD '\n' scan) ----
  ;; Split text at [$tptr, $tptr+$tlen) into lines (each with its '\n', the last
  ;; one without when the text does not end in one), record (ptr,len) pairs at
  ;; $lptr and interned ids at $iptr. Returns the line count.
  (func $splitIntern (param $tptr i32) (param $tlen i32) (param $lptr i32) (param $iptr i32) (result i32)
    (local $pos i32) (local $end i32) (local $start i32) (local $count i32)
    (local $mask i32) (local $chunk i32) (local $b i32) (local $lend i32) (local $llen i32)
    (local $v v128)
    (local.set $pos (local.get $tptr))
    (local.set $end (i32.add (local.get $tptr) (local.get $tlen)))
    (local.set $start (local.get $tptr))
    (local.set $count (i32.const 0))
    (block $scanDone
      (loop $scan
        (br_if $scanDone (i32.ge_u (local.get $pos) (local.get $end)))
        (local.set $chunk (i32.sub (local.get $end) (local.get $pos)))
        (if (i32.gt_u (local.get $chunk) (i32.const 16)) (then (local.set $chunk (i32.const 16))))
        (local.set $v (v128.load (local.get $pos)))
        (local.set $mask (i8x16.bitmask (i8x16.eq (local.get $v) (i8x16.splat (i32.const 10)))))
        (local.set $mask (i32.and (local.get $mask)
                                  (i32.sub (i32.shl (i32.const 1) (local.get $chunk)) (i32.const 1))))
        (block $bitsDone
          (loop $bits
            (br_if $bitsDone (i32.eqz (local.get $mask)))
            (local.set $b (i32.ctz (local.get $mask)))
            (local.set $mask (i32.and (local.get $mask) (i32.sub (local.get $mask) (i32.const 1))))
            (local.set $lend (i32.add (local.get $pos) (local.get $b)))
            (local.set $llen (i32.add (i32.sub (local.get $lend) (local.get $start)) (i32.const 1)))
            (i32.store (i32.add (local.get $lptr) (i32.shl (local.get $count) (i32.const 3))) (local.get $start))
            (i32.store (i32.add (i32.add (local.get $lptr) (i32.shl (local.get $count) (i32.const 3))) (i32.const 4)) (local.get $llen))
            (i32.store (i32.add (local.get $iptr) (i32.shl (local.get $count) (i32.const 2)))
                       (call $intern (local.get $start) (local.get $llen)))
            (local.set $count (i32.add (local.get $count) (i32.const 1)))
            (local.set $start (i32.add (local.get $lend) (i32.const 1)))
            (br $bits)
          )
        )
        (local.set $pos (i32.add (local.get $pos) (local.get $chunk)))
        (br $scan)
      )
    )
    (if (i32.lt_u (local.get $start) (local.get $end))
      (then
        (local.set $llen (i32.sub (local.get $end) (local.get $start)))
        (i32.store (i32.add (local.get $lptr) (i32.shl (local.get $count) (i32.const 3))) (local.get $start))
        (i32.store (i32.add (i32.add (local.get $lptr) (i32.shl (local.get $count) (i32.const 3))) (i32.const 4)) (local.get $llen))
        (i32.store (i32.add (local.get $iptr) (i32.shl (local.get $count) (i32.const 2)))
                   (call $intern (local.get $start) (local.get $llen)))
        (local.set $count (i32.add (local.get $count) (i32.const 1)))))
    (local.get $count)
  )

  ;; gather 4 i32 ids from $base + $idx[lane]*4.
  (func $gather (param $base i32) (param $idx v128) (result v128)
    (local $v v128)
    (local.set $v (v128.load32_zero (i32.add (local.get $base) (i32.shl (i32x4.extract_lane 0 (local.get $idx)) (i32.const 2)))))
    (local.set $v (v128.load32_lane 1 (i32.add (local.get $base) (i32.shl (i32x4.extract_lane 1 (local.get $idx)) (i32.const 2))) (local.get $v)))
    (local.set $v (v128.load32_lane 2 (i32.add (local.get $base) (i32.shl (i32x4.extract_lane 2 (local.get $idx)) (i32.const 2))) (local.get $v)))
    (local.set $v (v128.load32_lane 3 (i32.add (local.get $base) (i32.shl (i32x4.extract_lane 3 (local.get $idx)) (i32.const 2))) (local.get $v)))
    (local.get $v)
  )

  ;; ---- Myers forward search (SIMD, 8 lanes of u16) ----
  ;; Reads $gABase/$gBBase (middle id arrays), $gMidN/$gMidM. Sets $gD/$gKFinal.
  ;; V rows are stored compactly as u16: row d holds d+1 slots, slot j = diagonal k=-d+2j.
  ;; History rows are laid consecutively in HIST; row d starts at d*(d+1)/2 slots.
  ;; x values fit u16 (N, M <= 40000 < 65536); missing = 0xFFFF.
  (func $myers
    (local $N i32) (local $M i32) (local $d i32) (local $x i32) (local $y i32)
    (local $k0 i32) (local $j0 i32) (local $nBlocks i32) (local $bi i32)
    (local $sDel i32) (local $histRow i32) (local $tmask i32) (local $tmp i32)
    (local $kVec v128) (local $delVec v128) (local $insVec v128)
    (local $insOk v128) (local $cmpDel v128) (local $cmpIns v128)
    (local $x0 v128) (local $xv v128) (local $yv v128)
    (local $aIdsLo v128) (local $aIdsHi v128) (local $bIdsLo v128) (local $bIdsHi v128) (local $m v128)
    (local.set $N (global.get $gMidN))
    (local.set $M (global.get $gMidM))
    ;; d = 0: scalar snake from (0,0)
    (local.set $x (i32.const 0))
    (local.set $y (i32.const 0))
    (block $s0
      (loop $l0
        (br_if $s0 (i32.ge_u (local.get $x) (local.get $N)))
        (br_if $s0 (i32.ge_u (local.get $y) (local.get $M)))
        (br_if $s0 (i32.ne (i32.load (i32.add (global.get $gABase) (i32.shl (local.get $x) (i32.const 2))))
                           (i32.load (i32.add (global.get $gBBase) (i32.shl (local.get $y) (i32.const 2))))))
        (local.set $x (i32.add (local.get $x) (i32.const 1)))
        (local.set $y (i32.add (local.get $y) (i32.const 1)))
        (br $l0)
      )
    )
    (i32.store16 (global.get $gVPrev) (local.get $x))
    (i32.store16 (global.get $HIST) (local.get $x))
    ;; -1 padding past row 0 (slots 1..8) so the next d's out-of-range reads fail lt_u.
    (v128.store (i32.add (global.get $gVPrev) (i32.const 2)) (i16x8.splat (i32.const -1)))
    (if (i32.and (i32.eq (local.get $x) (local.get $N)) (i32.eq (local.get $y) (local.get $M)))
      (then (global.set $gD (i32.const 0)) (global.set $gKFinal (i32.const 0)) (return)))
    (local.set $d (i32.const 1))
    (block $dDone
      (loop $dLoop
        (br_if $dDone (i32.gt_u (local.get $d) (i32.add (local.get $N) (local.get $M))))
        (if (i32.gt_u (local.get $d) (i32.const 5200)) (then (unreachable))) ;; history capacity guard
        (local.set $histRow (i32.add (global.get $HIST)
          (i32.shl (i32.div_u (i32.mul (local.get $d) (i32.add (local.get $d) (i32.const 1))) (i32.const 2)) (i32.const 1))))
        (local.set $nBlocks (i32.shr_u (i32.add (i32.add (local.get $d) (i32.const 1)) (i32.const 7)) (i32.const 3)))
        (local.set $k0 (i32.sub (i32.const 0) (local.get $d)))
        (local.set $j0 (i32.const 0))
        (local.set $bi (i32.const 0))
        (block $blocksDone
          (loop $blocks
            (br_if $blocksDone (i32.ge_u (local.get $bi) (local.get $nBlocks)))
            (local.set $kVec (i16x8.add (i16x8.splat (local.get $k0)) (v128.const i16x8 0 2 4 6 8 10 12 14)))
            ;; del source slots are consecutive: sDel..sDel+7; ins source sDel+1..sDel+8.
            (local.set $sDel (i32.shr_s (i32.sub (i32.add (local.get $k0) (local.get $d)) (i32.const 2)) (i32.const 1)))
            (local.set $delVec (v128.load (i32.add (global.get $gVPrev) (i32.shl (local.get $sDel) (i32.const 1)))))
            (local.set $insVec (v128.load (i32.add (global.get $gVPrev) (i32.shl (i32.add (local.get $sDel) (i32.const 1)) (i32.const 1)))))
            ;; validity: Vprev holds 0xFFFF (missing, guard, or -1 padding) for every
            ;; diagonal a lane must not take; a real path's yPrev is always >= 0.
            (local.set $insOk (i16x8.lt_u (i16x8.sub (local.get $insVec)
                                                     (i16x8.add (local.get $kVec) (i16x8.splat (i32.const 1))))
                                          (i16x8.splat (local.get $M))))
            ;; candidates: xDel = delVec+1 (0xFFFF+1 wraps to 0 = invalid),
            ;; xIns = insVec (masked to 0 when invalid). Deletion wins ties.
            (local.set $cmpDel (i16x8.add (local.get $delVec) (i16x8.splat (i32.const 1))))
            (local.set $cmpIns (v128.bitselect (local.get $insVec) (i16x8.splat (i32.const 0)) (local.get $insOk)))
            (local.set $x0 (v128.bitselect (local.get $cmpDel) (local.get $cmpIns)
                                           (i16x8.ge_u (local.get $cmpDel) (local.get $cmpIns))))
            (local.set $xv (local.get $x0))
            (local.set $yv (i16x8.sub (local.get $xv) (local.get $kVec)))
            ;; snake: advance every lane whose current lines are equal, until none match.
            ;; (load32_lane only takes lanes 0..3, so ids gather into two v128s;
            ;; the two i32x4 eq masks merge back to i16x8 via narrow, which keeps
            ;; 0xFFFFFFFF -> 0xFFFF and 0 -> 0 exactly.)
            (block $snakeDone
              (loop $snake
                (local.set $aIdsLo (v128.load32_zero (i32.add (global.get $gABase) (i32.shl (i16x8.extract_lane_u 0 (local.get $xv)) (i32.const 2)))))
                (local.set $aIdsLo (v128.load32_lane 1 (i32.add (global.get $gABase) (i32.shl (i16x8.extract_lane_u 1 (local.get $xv)) (i32.const 2))) (local.get $aIdsLo)))
                (local.set $aIdsLo (v128.load32_lane 2 (i32.add (global.get $gABase) (i32.shl (i16x8.extract_lane_u 2 (local.get $xv)) (i32.const 2))) (local.get $aIdsLo)))
                (local.set $aIdsLo (v128.load32_lane 3 (i32.add (global.get $gABase) (i32.shl (i16x8.extract_lane_u 3 (local.get $xv)) (i32.const 2))) (local.get $aIdsLo)))
                (local.set $aIdsHi (v128.load32_zero (i32.add (global.get $gABase) (i32.shl (i16x8.extract_lane_u 4 (local.get $xv)) (i32.const 2)))))
                (local.set $aIdsHi (v128.load32_lane 1 (i32.add (global.get $gABase) (i32.shl (i16x8.extract_lane_u 5 (local.get $xv)) (i32.const 2))) (local.get $aIdsHi)))
                (local.set $aIdsHi (v128.load32_lane 2 (i32.add (global.get $gABase) (i32.shl (i16x8.extract_lane_u 6 (local.get $xv)) (i32.const 2))) (local.get $aIdsHi)))
                (local.set $aIdsHi (v128.load32_lane 3 (i32.add (global.get $gABase) (i32.shl (i16x8.extract_lane_u 7 (local.get $xv)) (i32.const 2))) (local.get $aIdsHi)))
                (local.set $bIdsLo (v128.load32_zero (i32.add (global.get $gBBase) (i32.shl (i16x8.extract_lane_u 0 (local.get $yv)) (i32.const 2)))))
                (local.set $bIdsLo (v128.load32_lane 1 (i32.add (global.get $gBBase) (i32.shl (i16x8.extract_lane_u 1 (local.get $yv)) (i32.const 2))) (local.get $bIdsLo)))
                (local.set $bIdsLo (v128.load32_lane 2 (i32.add (global.get $gBBase) (i32.shl (i16x8.extract_lane_u 2 (local.get $yv)) (i32.const 2))) (local.get $bIdsLo)))
                (local.set $bIdsLo (v128.load32_lane 3 (i32.add (global.get $gBBase) (i32.shl (i16x8.extract_lane_u 3 (local.get $yv)) (i32.const 2))) (local.get $bIdsLo)))
                (local.set $bIdsHi (v128.load32_zero (i32.add (global.get $gBBase) (i32.shl (i16x8.extract_lane_u 4 (local.get $yv)) (i32.const 2)))))
                (local.set $bIdsHi (v128.load32_lane 1 (i32.add (global.get $gBBase) (i32.shl (i16x8.extract_lane_u 5 (local.get $yv)) (i32.const 2))) (local.get $bIdsHi)))
                (local.set $bIdsHi (v128.load32_lane 2 (i32.add (global.get $gBBase) (i32.shl (i16x8.extract_lane_u 6 (local.get $yv)) (i32.const 2))) (local.get $bIdsHi)))
                (local.set $bIdsHi (v128.load32_lane 3 (i32.add (global.get $gBBase) (i32.shl (i16x8.extract_lane_u 7 (local.get $yv)) (i32.const 2))) (local.get $bIdsHi)))
                (local.set $m (v128.and
                                (v128.and (i16x8.lt_u (local.get $xv) (i16x8.splat (local.get $N)))
                                          (i16x8.lt_u (local.get $yv) (i16x8.splat (local.get $M))))
                                (i16x8.narrow_i32x4_s
                                  (i32x4.eq (local.get $aIdsLo) (local.get $bIdsLo))
                                  (i32x4.eq (local.get $aIdsHi) (local.get $bIdsHi)))))
                (br_if $snakeDone (i32.eqz (i16x8.bitmask (local.get $m))))
                (local.set $xv (i16x8.add (local.get $xv) (v128.and (local.get $m) (i16x8.splat (i32.const 1)))))
                (local.set $yv (i16x8.add (local.get $yv) (v128.and (local.get $m) (i16x8.splat (i32.const 1)))))
                (br $snake)
              )
            )
            ;; store this block into the current row and into history.
            (v128.store (i32.add (global.get $gVCurr) (i32.shl (local.get $j0) (i32.const 1))) (local.get $xv))
            (v128.store (i32.add (local.get $histRow) (i32.shl (local.get $j0) (i32.const 1))) (local.get $xv))
            ;; termination: one vector check on the FINAL values; lowest set bit wins.
            (local.set $tmask (i16x8.bitmask
              (v128.and (i16x8.eq (local.get $xv) (i16x8.splat (local.get $N)))
                        (i16x8.eq (local.get $yv) (i16x8.splat (local.get $M))))))
            (if (i32.ne (local.get $tmask) (i32.const 0))
              (then
                (global.set $gD (local.get $d))
                (global.set $gKFinal (i32.add (local.get $k0) (i32.shl (i32.ctz (local.get $tmask)) (i32.const 1))))
                (return)))
            (local.set $k0 (i32.add (local.get $k0) (i32.const 16)))
            (local.set $j0 (i32.add (local.get $j0) (i32.const 8)))
            (local.set $bi (i32.add (local.get $bi) (i32.const 1)))
            (br $blocks)
          )
        )
        ;; -1 padding past this row (slots d+1..d+8) for the next d's reads.
        (v128.store (i32.add (global.get $gVCurr) (i32.shl (i32.add (local.get $d) (i32.const 1)) (i32.const 1)))
                    (i16x8.splat (i32.const -1)))
        ;; swap V buffers for the next d.
        (local.set $tmp (global.get $gVPrev))
        (global.set $gVPrev (global.get $gVCurr))
        (global.set $gVCurr (local.get $tmp))
        (local.set $d (i32.add (local.get $d) (i32.const 1)))
        (br $dLoop)
      )
    )
    (unreachable)
  )

  ;; ---- backtrack (scalar) ----
  ;; Walk from (D, kFinal) back to d=0 over the history rows; push runs
  ;; (kind byte as i32: 61 '=', 45 '-', 43 '+') into RUNS in reverse order.
  (func $pushRun (param $kind i32) (param $count i32)
    (i32.store (i32.add (global.get $RUNS) (i32.shl (global.get $gRunCount) (i32.const 3))) (local.get $kind))
    (i32.store (i32.add (i32.add (global.get $RUNS) (i32.shl (global.get $gRunCount) (i32.const 3))) (i32.const 4)) (local.get $count))
    (global.set $gRunCount (i32.add (global.get $gRunCount) (i32.const 1)))
  )

  (func $backtrack
    (local $x i32) (local $y i32) (local $k i32) (local $d i32)
    (local $rowBase i32) (local $sDel i32) (local $sIns i32)
    (local $pvDel i32) (local $pvIns i32) (local $byDel i32) (local $byIns i32)
    (local $isDel i32) (local $x0 i32) (local $y0 i32) (local $snake i32) (local $yPrev i32)
    (global.set $gRunCount (i32.const 0))
    (local.set $x (global.get $gMidN))
    (local.set $y (global.get $gMidM))
    (local.set $k (global.get $gKFinal))
    (local.set $d (global.get $gD))
    (block $done
      (loop $l
        (br_if $done (i32.lt_s (local.get $d) (i32.const 1)))
        ;; history row d-1 starts at (d-1)*d/2 slots.
        (local.set $rowBase (i32.add (global.get $HIST)
          (i32.shl (i32.div_u (i32.mul (i32.sub (local.get $d) (i32.const 1)) (local.get $d)) (i32.const 2)) (i32.const 1))))
        ;; deletion source diagonal k-1 at d-1 (slot (k-1+(d-1))/2 when in range).
        (local.set $pvDel (i32.const -1))
        (if (i32.and (i32.ge_s (i32.sub (local.get $k) (i32.const 1)) (i32.sub (i32.const 0) (i32.sub (local.get $d) (i32.const 1))))
                     (i32.le_s (i32.sub (local.get $k) (i32.const 1)) (i32.sub (local.get $d) (i32.const 1))))
          (then
            (local.set $sDel (i32.div_u (i32.add (i32.sub (local.get $k) (i32.const 1)) (i32.sub (local.get $d) (i32.const 1))) (i32.const 2)))
            (local.set $pvDel (i32.load16_u (i32.add (local.get $rowBase) (i32.shl (local.get $sDel) (i32.const 1)))))))
        (local.set $byDel (i32.const -2))
        (if (i32.lt_u (local.get $pvDel) (global.get $gMidN))
          (then (local.set $byDel (local.get $pvDel))))
        ;; insertion source diagonal k+1 at d-1.
        (local.set $pvIns (i32.const -1))
        (if (i32.and (i32.ge_s (i32.add (local.get $k) (i32.const 1)) (i32.sub (i32.const 0) (i32.sub (local.get $d) (i32.const 1))))
                     (i32.le_s (i32.add (local.get $k) (i32.const 1)) (i32.sub (local.get $d) (i32.const 1))))
          (then
            (local.set $sIns (i32.div_u (i32.add (i32.add (local.get $k) (i32.const 1)) (i32.sub (local.get $d) (i32.const 1))) (i32.const 2)))
            (local.set $pvIns (i32.load16_u (i32.add (local.get $rowBase) (i32.shl (local.get $sIns) (i32.const 1)))))))
        (local.set $yPrev (i32.sub (local.get $pvIns) (i32.add (local.get $k) (i32.const 1))))
        (local.set $byIns (i32.const -2))
        (if (i32.lt_u (local.get $yPrev) (global.get $gMidM))
          (then (local.set $byIns (i32.sub (local.get $pvIns) (i32.const 1)))))
        (if (i32.and (i32.eq (local.get $byDel) (i32.const -2)) (i32.eq (local.get $byIns) (i32.const -2)))
          (then (unreachable)))
        (local.set $isDel (i32.ge_s (local.get $byDel) (local.get $byIns)))
        (if (local.get $isDel)
          (then (local.set $x0 (i32.add (local.get $pvDel) (i32.const 1))))
          (else (local.set $x0 (local.get $pvIns))))
        (local.set $y0 (i32.sub (local.get $x0) (local.get $k)))
        (local.set $snake (i32.sub (local.get $x) (local.get $x0)))
        (if (i32.gt_s (local.get $snake) (i32.const 0))
          (then (call $pushRun (i32.const 61) (local.get $snake))))
        (if (local.get $isDel)
          (then (call $pushRun (i32.const 45) (i32.const 1)))
          (else (call $pushRun (i32.const 43) (i32.const 1))))
        (if (local.get $isDel)
          (then (local.set $x (i32.sub (local.get $x0) (i32.const 1))) (local.set $y (local.get $y0)) (local.set $k (i32.sub (local.get $k) (i32.const 1))))
          (else (local.set $x (local.get $x0)) (local.set $y (i32.sub (local.get $y0) (i32.const 1))) (local.set $k (i32.add (local.get $k) (i32.const 1)))))
        (local.set $d (i32.sub (local.get $d) (i32.const 1)))
        (br $l)
      )
    )
    (if (i32.gt_s (local.get $x) (i32.const 0))
      (then (call $pushRun (i32.const 61) (local.get $x))))
  )

  ;; ---- patch formatting ----
  (func $storeRun (param $base i32) (param $idx i32) (param $kind i32) (param $count i32)
    (i32.store (i32.add (local.get $base) (i32.shl (local.get $idx) (i32.const 3))) (local.get $kind))
    (i32.store (i32.add (i32.add (local.get $base) (i32.shl (local.get $idx) (i32.const 3))) (i32.const 4)) (local.get $count))
  )

  ;; Write one patch line: op byte + line bytes; if the line has no trailing
  ;; newline, add one plus a '%' line. Advances $gPatchCur.
  (func $writeLine (param $op i32) (param $linesBase i32) (param $idx i32)
    (local $lp i32) (local $ll i32)
    (local.set $lp (i32.load (i32.add (local.get $linesBase) (i32.shl (local.get $idx) (i32.const 3)))))
    (local.set $ll (i32.load (i32.add (i32.add (local.get $linesBase) (i32.shl (local.get $idx) (i32.const 3))) (i32.const 4))))
    (i32.store8 (global.get $gPatchCur) (local.get $op))
    (global.set $gPatchCur (i32.add (global.get $gPatchCur) (i32.const 1)))
    (memory.copy (global.get $gPatchCur) (local.get $lp) (local.get $ll))
    (global.set $gPatchCur (i32.add (global.get $gPatchCur) (local.get $ll)))
    (if (i32.ne (i32.load8_u (i32.add (local.get $lp) (i32.sub (local.get $ll) (i32.const 1)))) (i32.const 10))
      (then
        (i32.store8 (global.get $gPatchCur) (i32.const 10))
        (global.set $gPatchCur (i32.add (global.get $gPatchCur) (i32.const 1)))
        (i32.store8 (global.get $gPatchCur) (i32.const 37))
        (global.set $gPatchCur (i32.add (global.get $gPatchCur) (i32.const 1)))
        (i32.store8 (global.get $gPatchCur) (i32.const 10))
        (global.set $gPatchCur (i32.add (global.get $gPatchCur) (i32.const 1)))))
  )

  ;; Build the patch of the current case into PATCH; returns its length.
  (func $formatPatch (result i32)
    (local $fi i32) (local $ri i32) (local $kind i32) (local $cnt i32)
    (local $o i32) (local $p i32) (local $ci i32) (local $li i32)
    (local $co i32) (local $cp i32) (local $cd i32) (local $cn i32)
    (local $hi i32) (local $cj i32) (local $at i32) (local $ii i32)
    (local $oldStart i32) (local $newStart i32) (local $after i32) (local $oldEnd i32) (local $newEnd i32)
    (local $firstO i32) (local $firstP i32) (local $lastO i32) (local $lastD i32) (local $lastP i32) (local $lastI i32)
    (local $prevEnd i32) (local $cur i32)
    ;; forward runs: [KEEP prefix] + backtrack runs (stored reversed) + [KEEP suffix]
    (global.set $gFRunCount (i32.const 0))
    (if (i32.gt_s (global.get $gPrefix) (i32.const 0))
      (then
        (call $storeRun (global.get $FRUNS) (i32.const 0) (i32.const 61) (global.get $gPrefix))
        (global.set $gFRunCount (i32.const 1))))
    (local.set $ri (i32.sub (global.get $gRunCount) (i32.const 1)))
    (block $revDone
      (loop $rev
        (br_if $revDone (i32.lt_s (local.get $ri) (i32.const 0)))
        (local.set $kind (i32.load (i32.add (global.get $RUNS) (i32.shl (local.get $ri) (i32.const 3)))))
        (local.set $cnt (i32.load (i32.add (i32.add (global.get $RUNS) (i32.shl (local.get $ri) (i32.const 3))) (i32.const 4))))
        (call $storeRun (global.get $FRUNS) (global.get $gFRunCount) (local.get $kind) (local.get $cnt))
        (global.set $gFRunCount (i32.add (global.get $gFRunCount) (i32.const 1)))
        (local.set $ri (i32.sub (local.get $ri) (i32.const 1)))
        (br $rev)
      )
    )
    (if (i32.gt_s (global.get $gSuffix) (i32.const 0))
      (then
        (call $storeRun (global.get $FRUNS) (global.get $gFRunCount) (i32.const 61) (global.get $gSuffix))
        (global.set $gFRunCount (i32.add (global.get $gFRunCount) (i32.const 1)))))
    ;; change records: {o, p, dels, ins} x 16 bytes at CHANGES.
    (global.set $gChangeCount (i32.const 0))
    (global.set $gDeleted (i32.const 0))
    (global.set $gInserted (i32.const 0))
    (local.set $o (i32.const 0))
    (local.set $p (i32.const 0))
    (local.set $fi (i32.const 0))
    (block $chgDone
      (loop $chg
        (br_if $chgDone (i32.ge_u (local.get $fi) (global.get $gFRunCount)))
        (local.set $kind (i32.load (i32.add (global.get $FRUNS) (i32.shl (local.get $fi) (i32.const 3)))))
        (local.set $cnt (i32.load (i32.add (i32.add (global.get $FRUNS) (i32.shl (local.get $fi) (i32.const 3))) (i32.const 4))))
        (if (i32.eq (local.get $kind) (i32.const 61))
          (then
            (local.set $o (i32.add (local.get $o) (local.get $cnt)))
            (local.set $p (i32.add (local.get $p) (local.get $cnt))))
          (else
            ;; reuse last change when positions line up, else push a new one.
            (local.set $ci (i32.const -1))
            (if (i32.gt_s (global.get $gChangeCount) (i32.const 0))
              (then
                (local.set $li (i32.sub (global.get $gChangeCount) (i32.const 1)))
                (local.set $co (i32.load (i32.add (global.get $CHANGES) (i32.shl (local.get $li) (i32.const 4)))))
                (local.set $cp (i32.load (i32.add (i32.add (global.get $CHANGES) (i32.shl (local.get $li) (i32.const 4))) (i32.const 4))))
                (local.set $cd (i32.load (i32.add (i32.add (global.get $CHANGES) (i32.shl (local.get $li) (i32.const 4))) (i32.const 8))))
                (local.set $cn (i32.load (i32.add (i32.add (global.get $CHANGES) (i32.shl (local.get $li) (i32.const 4))) (i32.const 12))))
                (if (i32.and (i32.eq (i32.add (local.get $co) (local.get $cd)) (local.get $o))
                             (i32.eq (i32.add (local.get $cp) (local.get $cn)) (local.get $p)))
                  (then (local.set $ci (local.get $li))))))
            (if (i32.eq (local.get $ci) (i32.const -1))
              (then
                (local.set $ci (global.get $gChangeCount))
                (i32.store (i32.add (global.get $CHANGES) (i32.shl (local.get $ci) (i32.const 4))) (local.get $o))
                (i32.store (i32.add (i32.add (global.get $CHANGES) (i32.shl (local.get $ci) (i32.const 4))) (i32.const 4)) (local.get $p))
                (i32.store (i32.add (i32.add (global.get $CHANGES) (i32.shl (local.get $ci) (i32.const 4))) (i32.const 8)) (i32.const 0))
                (i32.store (i32.add (i32.add (global.get $CHANGES) (i32.shl (local.get $ci) (i32.const 4))) (i32.const 12)) (i32.const 0))
                (global.set $gChangeCount (i32.add (global.get $gChangeCount) (i32.const 1)))))
            (if (i32.eq (local.get $kind) (i32.const 45))
              (then
                (i32.store (i32.add (i32.add (global.get $CHANGES) (i32.shl (local.get $ci) (i32.const 4))) (i32.const 8))
                           (i32.add (i32.load (i32.add (i32.add (global.get $CHANGES) (i32.shl (local.get $ci) (i32.const 4))) (i32.const 8))) (local.get $cnt)))
                (local.set $o (i32.add (local.get $o) (local.get $cnt)))
                (global.set $gDeleted (i32.add (global.get $gDeleted) (local.get $cnt))))
              (else
                (i32.store (i32.add (i32.add (global.get $CHANGES) (i32.shl (local.get $ci) (i32.const 4))) (i32.const 12))
                           (i32.add (i32.load (i32.add (i32.add (global.get $CHANGES) (i32.shl (local.get $ci) (i32.const 4))) (i32.const 12))) (local.get $cnt)))
                (local.set $p (i32.add (local.get $p) (local.get $cnt)))
                (global.set $gInserted (i32.add (global.get $gInserted) (local.get $cnt)))))))
        (local.set $fi (i32.add (local.get $fi) (i32.const 1)))
        (br $chg)
      )
    )
    ;; count hunks: changes at most 6 kept lines apart share one.
    (global.set $gHunks (i32.const 0))
    (local.set $prevEnd (i32.const -1))
    (local.set $ci (i32.const 0))
    (block $hDone
      (loop $hl
        (br_if $hDone (i32.ge_u (local.get $ci) (global.get $gChangeCount)))
        (local.set $co (i32.load (i32.add (global.get $CHANGES) (i32.shl (local.get $ci) (i32.const 4)))))
        (local.set $cd (i32.load (i32.add (i32.add (global.get $CHANGES) (i32.shl (local.get $ci) (i32.const 4))) (i32.const 8))))
        (if (i32.or (i32.eq (local.get $prevEnd) (i32.const -1))
                    (i32.gt_s (i32.sub (local.get $co) (local.get $prevEnd)) (i32.const 6)))
          (then (global.set $gHunks (i32.add (global.get $gHunks) (i32.const 1)))))
        (local.set $prevEnd (i32.add (local.get $co) (local.get $cd)))
        (local.set $ci (i32.add (local.get $ci) (i32.const 1)))
        (br $hl)
      )
    )
    ;; header line
    (global.set $gPatchCur (global.get $PATCH))
    (local.set $cur (call $copyLit (global.get $gPatchCur) (global.get $L_HDR) (i32.const 19)))
    (local.set $cur (i32.add (local.get $cur) (call $itoa (global.get $gNLines) (local.get $cur))))
    (local.set $cur (call $copyLit (local.get $cur) (global.get $L_NEW2) (i32.const 5)))
    (local.set $cur (i32.add (local.get $cur) (call $itoa (global.get $gMLines) (local.get $cur))))
    (local.set $cur (call $copyLit (local.get $cur) (global.get $L_HUNKS) (i32.const 7)))
    (local.set $cur (i32.add (local.get $cur) (call $itoa (global.get $gHunks) (local.get $cur))))
    (local.set $cur (call $copyLit (local.get $cur) (global.get $L_DEL) (i32.const 9)))
    (local.set $cur (i32.add (local.get $cur) (call $itoa (global.get $gDeleted) (local.get $cur))))
    (local.set $cur (call $copyLit (local.get $cur) (global.get $L_INS) (i32.const 10)))
    (local.set $cur (i32.add (local.get $cur) (call $itoa (global.get $gInserted) (local.get $cur))))
    (i32.store8 (local.get $cur) (i32.const 10))
    (global.set $gPatchCur (i32.add (local.get $cur) (i32.const 1)))
    ;; hunks
    (local.set $ci (i32.const 0))
    (block $hunksDone
      (loop $hunks
        (br_if $hunksDone (i32.ge_u (local.get $ci) (global.get $gChangeCount)))
        ;; hunk = changes[ci..hi); extend while gap <= 6 kept lines.
        (local.set $hi (i32.add (local.get $ci) (i32.const 1)))
        (local.set $co (i32.load (i32.add (global.get $CHANGES) (i32.shl (local.get $ci) (i32.const 4)))))
        (local.set $cd (i32.load (i32.add (i32.add (global.get $CHANGES) (i32.shl (local.get $ci) (i32.const 4))) (i32.const 8))))
        (local.set $prevEnd (i32.add (local.get $co) (local.get $cd)))
        (block $extDone
          (loop $ext
            (br_if $extDone (i32.ge_u (local.get $hi) (global.get $gChangeCount)))
            (local.set $co (i32.load (i32.add (global.get $CHANGES) (i32.shl (local.get $hi) (i32.const 4)))))
            (br_if $extDone (i32.gt_s (i32.sub (local.get $co) (local.get $prevEnd)) (i32.const 6)))
            (local.set $cd (i32.load (i32.add (i32.add (global.get $CHANGES) (i32.shl (local.get $hi) (i32.const 4))) (i32.const 8))))
            (local.set $prevEnd (i32.add (local.get $co) (local.get $cd)))
            (local.set $hi (i32.add (local.get $hi) (i32.const 1)))
            (br $ext)
          )
        )
        ;; first/last change of this hunk
        (local.set $firstO (i32.load (i32.add (global.get $CHANGES) (i32.shl (local.get $ci) (i32.const 4)))))
        (local.set $firstP (i32.load (i32.add (i32.add (global.get $CHANGES) (i32.shl (local.get $ci) (i32.const 4))) (i32.const 4))))
        (local.set $li (i32.sub (local.get $hi) (i32.const 1)))
        (local.set $lastO (i32.load (i32.add (global.get $CHANGES) (i32.shl (local.get $li) (i32.const 4)))))
        (local.set $lastD (i32.load (i32.add (i32.add (global.get $CHANGES) (i32.shl (local.get $li) (i32.const 4))) (i32.const 8))))
        (local.set $lastP (i32.load (i32.add (i32.add (global.get $CHANGES) (i32.shl (local.get $li) (i32.const 4))) (i32.const 4))))
        (local.set $lastI (i32.load (i32.add (i32.add (global.get $CHANGES) (i32.shl (local.get $li) (i32.const 4))) (i32.const 12))))
        (local.set $oldStart (i32.sub (local.get $firstO) (i32.const 3)))
        (if (i32.lt_s (local.get $oldStart) (i32.const 0)) (then (local.set $oldStart (i32.const 0))))
        (local.set $newStart (i32.sub (local.get $firstP) (i32.sub (local.get $firstO) (local.get $oldStart))))
        (local.set $after (i32.sub (global.get $gNLines) (i32.add (local.get $lastO) (local.get $lastD))))
        (if (i32.gt_s (local.get $after) (i32.const 3)) (then (local.set $after (i32.const 3))))
        (local.set $oldEnd (i32.add (i32.add (local.get $lastO) (local.get $lastD)) (local.get $after)))
        (local.set $newEnd (i32.add (i32.add (local.get $lastP) (local.get $lastI)) (local.get $after)))
        ;; '@ os ol ns nl'
        (local.set $cur (call $copyLit (global.get $gPatchCur) (global.get $L_AT) (i32.const 2)))
        (local.set $cur (i32.add (local.get $cur) (call $itoa (i32.add (local.get $oldStart) (i32.const 1)) (local.get $cur))))
        (i32.store8 (local.get $cur) (i32.const 32)) (local.set $cur (i32.add (local.get $cur) (i32.const 1)))
        (local.set $cur (i32.add (local.get $cur) (call $itoa (i32.sub (local.get $oldEnd) (local.get $oldStart)) (local.get $cur))))
        (i32.store8 (local.get $cur) (i32.const 32)) (local.set $cur (i32.add (local.get $cur) (i32.const 1)))
        (local.set $cur (i32.add (local.get $cur) (call $itoa (i32.add (local.get $newStart) (i32.const 1)) (local.get $cur))))
        (i32.store8 (local.get $cur) (i32.const 32)) (local.set $cur (i32.add (local.get $cur) (i32.const 1)))
        (local.set $cur (i32.add (local.get $cur) (call $itoa (i32.sub (local.get $newEnd) (local.get $newStart)) (local.get $cur))))
        (i32.store8 (local.get $cur) (i32.const 10))
        (global.set $gPatchCur (i32.add (local.get $cur) (i32.const 1)))
        ;; hunk body
        (local.set $at (local.get $oldStart))
        (local.set $cj (local.get $ci))
        (block $bodyDone
          (loop $body
            (br_if $bodyDone (i32.ge_u (local.get $cj) (local.get $hi)))
            (local.set $co (i32.load (i32.add (global.get $CHANGES) (i32.shl (local.get $cj) (i32.const 4)))))
            (local.set $cp (i32.load (i32.add (i32.add (global.get $CHANGES) (i32.shl (local.get $cj) (i32.const 4))) (i32.const 4))))
            (local.set $cd (i32.load (i32.add (i32.add (global.get $CHANGES) (i32.shl (local.get $cj) (i32.const 4))) (i32.const 8))))
            (local.set $cn (i32.load (i32.add (i32.add (global.get $CHANGES) (i32.shl (local.get $cj) (i32.const 4))) (i32.const 12))))
            (block $kept1Done
              (loop $kept1
                (br_if $kept1Done (i32.ge_u (local.get $at) (local.get $co)))
                (call $writeLine (i32.const 61) (global.get $LINES_OLD) (local.get $at))
                (local.set $at (i32.add (local.get $at) (i32.const 1)))
                (br $kept1)
              )
            )
            (local.set $ii (i32.const 0))
            (block $delsDone
              (loop $dels
                (br_if $delsDone (i32.ge_u (local.get $ii) (local.get $cd)))
                (call $writeLine (i32.const 45) (global.get $LINES_OLD) (i32.add (local.get $co) (local.get $ii)))
                (local.set $ii (i32.add (local.get $ii) (i32.const 1)))
                (br $dels)
              )
            )
            (local.set $ii (i32.const 0))
            (block $insDone
              (loop $ins
                (br_if $insDone (i32.ge_u (local.get $ii) (local.get $cn)))
                (call $writeLine (i32.const 43) (global.get $LINES_NEW) (i32.add (local.get $cp) (local.get $ii)))
                (local.set $ii (i32.add (local.get $ii) (i32.const 1)))
                (br $ins)
              )
            )
            (local.set $at (i32.add (local.get $co) (local.get $cd)))
            (local.set $cj (i32.add (local.get $cj) (i32.const 1)))
            (br $body)
          )
        )
        (block $kept2Done
          (loop $kept2
            (br_if $kept2Done (i32.ge_u (local.get $at) (local.get $oldEnd)))
            (call $writeLine (i32.const 61) (global.get $LINES_OLD) (local.get $at))
            (local.set $at (i32.add (local.get $at) (i32.const 1)))
            (br $kept2)
          )
        )
        (local.set $ci (local.get $hi))
        (br $hunks)
      )
    )
    (i32.sub (global.get $gPatchCur) (global.get $PATCH))
  )

  ;; ---- JSON escaping for the batch output ----
  ;; Copy [$src, $src+$len) to $dst with JSON string escaping (no quotes).
  ;; Returns the new $dst.
  (func $writeJsonEscaped (param $dst i32) (param $src i32) (param $len i32) (result i32)
    (local $i i32) (local $b i32) (local $chunk v128) (local $mask i32)
    (local.set $i (i32.const 0))
    (block $done
      (loop $l
        (br_if $done (i32.ge_u (local.get $i) (local.get $len)))
        ;; bulk path: 16 raw bytes at once when none needs escaping
        ;; (no '"', no '\\', no byte < 32).
        (if (i32.ge_u (i32.sub (local.get $len) (local.get $i)) (i32.const 16))
          (then
            (local.set $chunk (v128.load (i32.add (local.get $src) (local.get $i))))
            (local.set $mask (i32.or
              (i32.or
                (i8x16.bitmask (i8x16.eq (local.get $chunk) (i8x16.splat (i32.const 34))))
                (i8x16.bitmask (i8x16.eq (local.get $chunk) (i8x16.splat (i32.const 92)))))
              (i8x16.bitmask (i8x16.lt_u (local.get $chunk) (i8x16.splat (i32.const 32))))))
            (if (i32.eqz (local.get $mask))
              (then
                (v128.store (local.get $dst) (local.get $chunk))
                (local.set $dst (i32.add (local.get $dst) (i32.const 16)))
                (local.set $i (i32.add (local.get $i) (i32.const 16)))
                (br $l)))))
        (local.set $b (i32.load8_u (i32.add (local.get $src) (local.get $i))))
        (if (i32.eq (local.get $b) (i32.const 34))
          (then
            (i32.store8 (local.get $dst) (i32.const 92)) (local.set $dst (i32.add (local.get $dst) (i32.const 1)))
            (i32.store8 (local.get $dst) (i32.const 34)) (local.set $dst (i32.add (local.get $dst) (i32.const 1)))))
        (if (i32.eq (local.get $b) (i32.const 92))
          (then
            (i32.store8 (local.get $dst) (i32.const 92)) (local.set $dst (i32.add (local.get $dst) (i32.const 1)))
            (i32.store8 (local.get $dst) (i32.const 92)) (local.set $dst (i32.add (local.get $dst) (i32.const 1)))))
        (if (i32.eq (local.get $b) (i32.const 10))
          (then
            (i32.store8 (local.get $dst) (i32.const 92)) (local.set $dst (i32.add (local.get $dst) (i32.const 1)))
            (i32.store8 (local.get $dst) (i32.const 110)) (local.set $dst (i32.add (local.get $dst) (i32.const 1)))))
        (if (i32.eq (local.get $b) (i32.const 13))
          (then
            (i32.store8 (local.get $dst) (i32.const 92)) (local.set $dst (i32.add (local.get $dst) (i32.const 1)))
            (i32.store8 (local.get $dst) (i32.const 114)) (local.set $dst (i32.add (local.get $dst) (i32.const 1)))))
        (if (i32.eq (local.get $b) (i32.const 9))
          (then
            (i32.store8 (local.get $dst) (i32.const 92)) (local.set $dst (i32.add (local.get $dst) (i32.const 1)))
            (i32.store8 (local.get $dst) (i32.const 116)) (local.set $dst (i32.add (local.get $dst) (i32.const 1)))))
        (if (i32.and (i32.lt_u (local.get $b) (i32.const 32))
                     (i32.and (i32.ne (local.get $b) (i32.const 10))
                              (i32.and (i32.ne (local.get $b) (i32.const 13)) (i32.ne (local.get $b) (i32.const 9)))))
          (then
            (i32.store8 (local.get $dst) (i32.const 92)) (local.set $dst (i32.add (local.get $dst) (i32.const 1)))
            (i32.store8 (local.get $dst) (i32.const 117)) (local.set $dst (i32.add (local.get $dst) (i32.const 1)))
            (i32.store8 (local.get $dst) (i32.const 48)) (local.set $dst (i32.add (local.get $dst) (i32.const 1)))
            (i32.store8 (local.get $dst) (i32.const 48)) (local.set $dst (i32.add (local.get $dst) (i32.const 1)))
            (i32.store8 (local.get $dst) (i32.load8_u (i32.add (global.get $L_HEX) (i32.shr_u (local.get $b) (i32.const 4)))))
            (local.set $dst (i32.add (local.get $dst) (i32.const 1)))
            (i32.store8 (local.get $dst) (i32.load8_u (i32.add (global.get $L_HEX) (i32.and (local.get $b) (i32.const 15)))))
            (local.set $dst (i32.add (local.get $dst) (i32.const 1)))))
        (if (i32.ge_u (local.get $b) (i32.const 32))
          (then
            (i32.store8 (local.get $dst) (local.get $b))
            (local.set $dst (i32.add (local.get $dst) (i32.const 1)))))
        (local.set $i (i32.add (local.get $i) (i32.const 1)))
        (br $l)
      )
    )
    (local.get $dst)
  )

  ;; ---- one case: split+intern, trim, Myers, backtrack, format ----
  ;; $gOldLen/$gNewLen hold the decoded text lengths (TEXT_OLD/TEXT_NEW).
  ;; Returns the patch length; patch bytes are at PATCH.
  (func $solveCase (result i32)
    (local $prefix i32) (local $suffix i32)
    ;; fresh intern table for this case (0xFF bytes -> every id field is -1)
    (memory.fill (global.get $INTERN) (i32.const 255) (i32.const 2097152))
    (global.set $gNextId (i32.const 0))
    (global.set $gNLines (call $splitIntern (global.get $TEXT_OLD) (global.get $gOldLen) (global.get $LINES_OLD) (global.get $IDS_OLD)))
    (global.set $gMLines (call $splitIntern (global.get $TEXT_NEW) (global.get $gNewLen) (global.get $LINES_NEW) (global.get $IDS_NEW)))
    ;; common prefix (on interned ids)
    (local.set $prefix (i32.const 0))
    (block $pdone
      (loop $pl
        (br_if $pdone (i32.ge_u (local.get $prefix) (global.get $gNLines)))
        (br_if $pdone (i32.ge_u (local.get $prefix) (global.get $gMLines)))
        (br_if $pdone (i32.ne (i32.load (i32.add (global.get $IDS_OLD) (i32.shl (local.get $prefix) (i32.const 2))))
                              (i32.load (i32.add (global.get $IDS_NEW) (i32.shl (local.get $prefix) (i32.const 2))))))
        (local.set $prefix (i32.add (local.get $prefix) (i32.const 1)))
        (br $pl)
      )
    )
    (global.set $gPrefix (local.get $prefix))
    ;; common suffix of what is left
    (local.set $suffix (i32.const 0))
    (block $sdone
      (loop $sl
        (br_if $sdone (i32.ge_u (local.get $suffix) (i32.sub (global.get $gNLines) (local.get $prefix))))
        (br_if $sdone (i32.ge_u (local.get $suffix) (i32.sub (global.get $gMLines) (local.get $prefix))))
        (br_if $sdone (i32.ne
          (i32.load (i32.add (global.get $IDS_OLD)
                             (i32.shl (i32.sub (i32.sub (global.get $gNLines) (i32.const 1)) (local.get $suffix)) (i32.const 2))))
          (i32.load (i32.add (global.get $IDS_NEW)
                             (i32.shl (i32.sub (i32.sub (global.get $gMLines) (i32.const 1)) (local.get $suffix)) (i32.const 2))))))
        (local.set $suffix (i32.add (local.get $suffix) (i32.const 1)))
        (br $sl)
      )
    )
    (global.set $gSuffix (local.get $suffix))
    (global.set $gMidN (i32.sub (i32.sub (global.get $gNLines) (local.get $prefix)) (local.get $suffix)))
    (global.set $gMidM (i32.sub (i32.sub (global.get $gMLines) (local.get $prefix)) (local.get $suffix)))
    (global.set $gABase (i32.add (global.get $IDS_OLD) (i32.shl (local.get $prefix) (i32.const 2))))
    (global.set $gBBase (i32.add (global.get $IDS_NEW) (i32.shl (local.get $prefix) (i32.const 2))))
    (global.set $gVPrev (global.get $VBUF0))
    (global.set $gVCurr (global.get $VBUF1))
    ;; guards: the word just before each V buffer reads as -1, so block 0's
    ;; sDel=-1 load fails lt_u. (VBUF0-4 is intern-slot padding; VBUF1-4 is
    ;; unused VBUF0 tail; both are safe to write.)
    (i32.store (i32.sub (global.get $VBUF0) (i32.const 4)) (i32.const -1))
    (i32.store (i32.sub (global.get $VBUF1) (i32.const 4)) (i32.const -1))
    (call $myers)
    (call $backtrack)
    (call $formatPatch)
  )

  ;; ---- batch entry: parse cases.json at IN, solve every case, write answers.json at OUT ----
  ;; Returns the answers.json length.
  (func $solveAll (param $inLen i32) (result i32)
    (local $p i32) (local $patchLen i32) (local $first i32)
    (global.set $gInLen (local.get $inLen))
    (local.set $p (call $skipWs (i32.const 0)))
    (local.set $p (call $expect (local.get $p) (i32.const 91))) ;; [
    (global.set $gOutCur (global.get $OUT))
    (i32.store8 (global.get $gOutCur) (i32.const 91))
    (global.set $gOutCur (i32.add (global.get $gOutCur) (i32.const 1)))
    (local.set $first (i32.const 1))
    (block $casesDone
      (loop $cases
        (local.set $p (call $skipWs (local.get $p)))
        (br_if $casesDone (i32.eq (i32.load8_u (local.get $p)) (i32.const 93))) ;; ]
        (local.set $p (call $expect (local.get $p) (i32.const 123))) ;; {
        (local.set $p (call $skipWs (local.get $p)))
        (local.set $p (call $expectLit (local.get $p) (global.get $L_ID) (i32.const 4)))
        (local.set $p (call $skipWs (local.get $p)))
        (local.set $p (call $expect (local.get $p) (i32.const 58))) ;; :
        (local.set $p (call $skipWs (local.get $p)))
        (local.set $p (call $parseString (local.get $p) (global.get $TMP))) ;; id, discarded
        (local.set $p (call $skipWs (local.get $p)))
        (local.set $p (call $expect (local.get $p) (i32.const 44))) ;; ,
        (local.set $p (call $skipWs (local.get $p)))
        (local.set $p (call $expectLit (local.get $p) (global.get $L_INPUT) (i32.const 7)))
        (local.set $p (call $skipWs (local.get $p)))
        (local.set $p (call $expect (local.get $p) (i32.const 58)))
        (local.set $p (call $skipWs (local.get $p)))
        (local.set $p (call $expect (local.get $p) (i32.const 123))) ;; {
        (local.set $p (call $skipWs (local.get $p)))
        (local.set $p (call $expectLit (local.get $p) (global.get $L_OLD) (i32.const 5)))
        (local.set $p (call $skipWs (local.get $p)))
        (local.set $p (call $expect (local.get $p) (i32.const 58)))
        (local.set $p (call $skipWs (local.get $p)))
        (local.set $p (call $parseString (local.get $p) (global.get $TEXT_OLD)))
        (global.set $gOldLen (global.get $gStrLen))
        (local.set $p (call $skipWs (local.get $p)))
        (local.set $p (call $expect (local.get $p) (i32.const 44)))
        (local.set $p (call $skipWs (local.get $p)))
        (local.set $p (call $expectLit (local.get $p) (global.get $L_NEW) (i32.const 5)))
        (local.set $p (call $skipWs (local.get $p)))
        (local.set $p (call $expect (local.get $p) (i32.const 58)))
        (local.set $p (call $skipWs (local.get $p)))
        (local.set $p (call $parseString (local.get $p) (global.get $TEXT_NEW)))
        (global.set $gNewLen (global.get $gStrLen))
        (local.set $p (call $skipWs (local.get $p)))
        (local.set $p (call $expect (local.get $p) (i32.const 125))) ;; }
        (local.set $p (call $skipWs (local.get $p)))
        (local.set $p (call $expect (local.get $p) (i32.const 125))) ;; }
        (local.set $patchLen (call $solveCase))
        (if (i32.eqz (local.get $first))
          (then
            (i32.store8 (global.get $gOutCur) (i32.const 44))
            (global.set $gOutCur (i32.add (global.get $gOutCur) (i32.const 1)))))
        (local.set $first (i32.const 0))
        (i32.store8 (global.get $gOutCur) (i32.const 34))
        (global.set $gOutCur (i32.add (global.get $gOutCur) (i32.const 1)))
        (global.set $gOutCur (call $writeJsonEscaped (global.get $gOutCur) (global.get $PATCH) (local.get $patchLen)))
        (i32.store8 (global.get $gOutCur) (i32.const 34))
        (global.set $gOutCur (i32.add (global.get $gOutCur) (i32.const 1)))
        (local.set $p (call $skipWs (local.get $p)))
        (if (i32.eq (i32.load8_u (local.get $p)) (i32.const 44))
          (then (local.set $p (i32.add (local.get $p) (i32.const 1))) (br $cases)))
        (if (i32.eq (i32.load8_u (local.get $p)) (i32.const 93))
          (then (br $casesDone)))
        (unreachable)
      )
    )
    (i32.store8 (global.get $gOutCur) (i32.const 93))
    (global.set $gOutCur (i32.add (global.get $gOutCur) (i32.const 1)))
    (i32.sub (global.get $gOutCur) (global.get $OUT))
  )

  ;; ---- single-case entry: parse {"old","new"} JSON at IN, solve it ----
  ;; Returns the patch length; patch bytes are at PATCH.
  (func $solveOne (param $inLen i32) (result i32)
    (local $p i32)
    (global.set $gInLen (local.get $inLen))
    (local.set $p (call $skipWs (i32.const 0)))
    (local.set $p (call $expect (local.get $p) (i32.const 123))) ;; {
    (local.set $p (call $skipWs (local.get $p)))
    (local.set $p (call $expectLit (local.get $p) (global.get $L_OLD) (i32.const 5)))
    (local.set $p (call $skipWs (local.get $p)))
    (local.set $p (call $expect (local.get $p) (i32.const 58)))
    (local.set $p (call $skipWs (local.get $p)))
    (local.set $p (call $parseString (local.get $p) (global.get $TEXT_OLD)))
    (global.set $gOldLen (global.get $gStrLen))
    (local.set $p (call $skipWs (local.get $p)))
    (local.set $p (call $expect (local.get $p) (i32.const 44)))
    (local.set $p (call $skipWs (local.get $p)))
    (local.set $p (call $expectLit (local.get $p) (global.get $L_NEW) (i32.const 5)))
    (local.set $p (call $skipWs (local.get $p)))
    (local.set $p (call $expect (local.get $p) (i32.const 58)))
    (local.set $p (call $skipWs (local.get $p)))
    (local.set $p (call $parseString (local.get $p) (global.get $TEXT_NEW)))
    (global.set $gNewLen (global.get $gStrLen))
    (local.set $p (call $skipWs (local.get $p)))
    (local.set $p (call $expect (local.get $p) (i32.const 125))) ;; }
    (call $solveCase)
  )

  (export "solveAll" (func $solveAll))
  (export "solveOne" (func $solveOne))
)
