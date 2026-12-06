
        ; =============================================================================
;  SUPER MARIO ENGINE                                   EL2003 COAL - Fall 2026
;  A 16-bit side-scrolling platform game in x86 Real Mode assembly.
;
;  Assembler : NASM        nasm -f bin mario.asm -o MARIO.COM
;  Run in    : DOSBox 0.74-3 or later (set cycles=max, see MARIO.CONF)
;  Display   : VGA mode 13h (320x200x256), off-screen frame buffer
;  Input     : own INT 09h keyboard handler (key-state table)
;  Timing    : own INT 08h timer handler (PIT reprogrammed to ~30 Hz)
;
;  Calling convention
;    * parameters are pushed on the stack (left to right), callee cleans (RET n)
;    * every procedure preserves all registers except those it returns
;      (functions return their result in AX)
;    * DS = ES = CS everywhere except inside the drawing procedures, which
;      load ES with the frame-buffer segment and restore it before returning
;
;  Fixed point  : 8.8 velocities.  Positions are 16.8: a pair of words
;                 [fraction in high byte][whole pixels], see AddFixed.
; =============================================================================
        bits    16
        org     100h

; ------------------------------------------------------------------ constants
SCREEN_W        equ     320
SCREEN_H        equ     200
TILE_SIZE       equ     16
MAP_W           equ     60
MAP_H           equ     12
WORLD_W         equ     960
MAX_CAM         equ     640
HUD_H           equ     16
FB_PARAS        equ     0FA0h           ; 64000 bytes in paragraphs
TIMER_DIV       equ     39773           ; PIT divisor -> 29.9998 Hz (also the
                                        ; 16-bit accumulator step that chains
                                        ; the BIOS handler at 18.2 Hz)
TICKS_PER_SEC   equ     30

; colours (indices into our palette, see 'palette')
COL_SKY         equ     1
COL_RED         equ     2
COL_BLACK       equ     6
COL_WHITE       equ     7
COL_YELLOW      equ     8

; scan codes
KEY_ESC         equ     01h
KEY_P           equ     19h
KEY_ENTER       equ     1Ch
KEY_LSHIFT      equ     2Ah
KEY_SPACE       equ     39h
KEY_LEFT        equ     4Bh
KEY_RIGHT       equ     4Dh
KEY_UP          equ     48h
KEY_DOWN        equ     50h
KEY_F1          equ     3Bh
KEY_F2          equ     3Ch
KEY_F3          equ     3Dh
KEY_F4          equ     3Eh

; game states (index into state_table)
ST_TITLE        equ     0
ST_PLAYING      equ     1
ST_PAUSED       equ     2
ST_DYING        equ     3
ST_LIFELOST     equ     4
ST_WINSEQ       equ     5
ST_LEVELDONE    equ     6
ST_GAMEOVER     equ     7
ST_EXIT         equ     8

; tile codes
TILE_SKY        equ     0
TILE_GROUND     equ     1
TILE_BRICK      equ     2
TILE_QCOIN      equ     3
TILE_QMUSH      equ     4
TILE_EMPTY      equ     5
TILE_STAIR      equ     10               ; last solid code (1..10 are solid)
TILE_COIN       equ     11
TILE_POLE_FIRST equ     12
TILE_POLE_LAST  equ     14

; physics (8.8 fixed point, per frame at 30 fps) - Appendix A.5
ACCEL           equ     0020h
FRICTION        equ     0010h
BRAKE           equ     0040h           ; opposite key: brakes faster than friction
WALK_MAX        equ     0180h
RUN_MAX         equ     0280h
GRAVITY         equ     0040h
JUMP_V          equ     0FA80h          ; -5.5
JUMP_CUT        equ     0FE00h          ; -2.0
MAX_FALL        equ     0400h
STOMP_BOUNCE    equ     0FD00h          ; -3.0
BOUNCE_HELD     equ     0FB00h          ; -5.0 (jump key held)
DEATH_HOP       equ     0FB00h          ; -5.0 -> about 48..50 pixels up
GOOMBA_SPD      equ     0080h
KOOPA_SPD       equ     00C0h
SHELL_SPD       equ     0300h
MUSH_SPD        equ     0100h

; game limits
START_LIVES     equ     3
MAX_LIVES       equ     99
LEVEL_TIME      equ     300
INVULN_FRAMES   equ     60              ; 2 seconds
FLAT_FRAMES     equ     30              ; flat Goomba, 1 second
GRACE_FRAMES    equ     8               ; shell kick grace
LIFELOST_FRAMES equ     60              ; 2 seconds
MAX_SCORE_HI    equ     000Fh           ; 999,999 = 000F423Fh
MAX_SCORE_LO    equ     423Fh

; entity records (enemy table, 16 bytes each)
E_TYPE          equ     0               ; db  0 free, 1 Goomba, 2 Koopa, 3 mushroom
E_STATE         equ     1               ; db  see EST_*
E_XL            equ     2               ; dw  x fraction (high byte)
E_X             equ     4               ; dw  x whole pixels (world)
E_YL            equ     6               ; dw  y fraction
E_Y             equ     8               ; dw  y whole pixels (top of sprite)
E_VX            equ     10              ; dw  signed 8.8
E_VY            equ     12              ; dw  signed 8.8
E_TIMER         equ     14              ; db  flat-Goomba timer
E_GRACE         equ     15              ; db  shell kick grace
E_SIZE          equ     16
ET_NONE         equ     0
ET_GOOMBA       equ     1
ET_KOOPA        equ     2
ET_MUSHROOM     equ     3
EST_IDLE        equ     0
EST_WALK        equ     1
EST_FLAT        equ     2
EST_SHELL       equ     3
EST_SLIDE       equ     4
ENEMY_SLOTS     equ     8
MUSH_SLOTS      equ     2
ENT_COUNT       equ     ENEMY_SLOTS + MUSH_SLOTS

; ------------------------------------------------------------------- macros
%macro PROC_ENTER 0                     ; procedure: preserves AX too
        push    bp
        mov     bp, sp
        push    ax
        push    bx
        push    cx
        push    dx
        push    si
        push    di
%endmacro

%macro PROC_LEAVE 1
        lea     sp, [bp-12]
        pop     di
        pop     si
        pop     dx
        pop     cx
        pop     bx
        pop     ax
        pop     bp
%if %1 = 0
        ret
%else
        ret     %1
%endif
%endmacro

%macro FUNC_ENTER 0                     ; function: returns a value in AX
        push    bp
        mov     bp, sp
        push    bx
        push    cx
        push    dx
        push    si
        push    di
%endmacro

%macro FUNC_LEAVE 1
        lea     sp, [bp-10]
        pop     di
        pop     si
        pop     dx
        pop     cx
        pop     bx
        pop     bp
%if %1 = 0
        ret
%else
        ret     %1
%endif
%endmacro

%macro TEXT 4                           ; x, y, string label, colour
        push    word %1
        push    word %2
        push    word %3
        push    word %4
        push    word 1
        call    DrawString
%endmacro

%macro TEXTBIG 5                        ; x, y, string label, colour, scale
        push    word %1
        push    word %2
        push    word %3
        push    word %4
        push    word %5
        call    DrawString
%endmacro

%macro NUM 6                            ; x, y, low word, high word, digits, colour
        push    word %1
        push    word %2
        push    word %3
        push    word %4
        push    word %5
        push    word %6
        call    DrawNumber
%endmacro

%macro RECT 5                           ; x, y, w, h, colour
        push    word %1
        push    word %2
        push    word %3
        push    word %4
        push    word %5
        call    FillRect
%endmacro

%macro SPRITE 4                         ; x, y, bitmap label, flags
        push    word %1
        push    word %2
        push    word %3
        push    word %4
        call    DrawSprite
%endmacro

%macro ENEMY 3                          ; type, tile column, tile row
        db      %1, EST_IDLE
        dw      0, (%2)*16, 0, (%3)*16, 0, 0
        db      0, 0
%endmacro

; =============================================================================
;  MODULE 1 - PROGRAM SKELETON, MEMORY, START-UP AND CLEAN EXIT
; =============================================================================
main:
        cld
        ; --- give back the memory we do not need, then allocate the frame
        ;     buffer as a second 64000-byte segment (INT 21h AH=4Ah / 48h)
        mov     bx, 1000h               ; keep 64 KB for code+data+stack
        mov     ah, 4Ah
        int     21h
        jc      .no_memory
        mov     bx, FB_PARAS
        mov     ah, 48h
        int     21h
        jc      .no_memory
        mov     [fb_seg], ax
        jmp     short .memory_ok
.no_memory:
        mov     dx, msg_no_memory
        mov     ah, 09h
        int     21h
        mov     ax, 4C01h
        int     21h
.memory_ok:
        ; --- convert the ASCII art and the level text into palette / tile codes
        push    word colour_pairs
        call    BuildXlat
        push    word art_start
        push    word art_end - art_start
        call    TranslateBlock
        push    word tile_pairs
        call    BuildXlat
        push    word level_original
        push    word MAP_W * MAP_H
        call    TranslateBlock
        ; --- BIOS font, video mode 13h, palette
        call    GetBiosFont
        mov     ax, 0013h
        int     10h
        call    SetPalette
        ; --- hardware interrupts
        call    InstallHandlers
        mov     byte [state], ST_TITLE
        mov     ax, [tick_counter]
        mov     [last_tick], ax
        call    FlushKeys

.main_loop:
        call    WaitTick                ; step 1 of every frame
        xor     bh, bh
        mov     bl, [state]
        cmp     bl, ST_EXIT
        je      .quit
        shl     bx, 1
        call    word [state_table + bx] ; jump table indexed by the state
        inc     word [frame_cnt]
        jmp     .main_loop

.quit:
        call    RemoveHandlers          ; restores keyboard, timer and PIT
        mov     ax, 0003h               ; back to 80x25 text mode
        int     10h
        mov     ax, 4C00h               ; exit to DOS
        int     21h

; -----------------------------------------------------------------------------
; BuildXlat(pairs)  - clears xlat_tab and fills it from a list of
;                     (character, value) byte pairs ended by a zero byte.
; -----------------------------------------------------------------------------
BuildXlat:
        PROC_ENTER
        push    es
        push    cs
        pop     es
        mov     di, xlat_tab
        mov     cx, 256
        xor     al, al
        rep     stosb
        mov     si, [bp+4]
.next:  lodsb
        or      al, al
        jz      .done
        mov     bl, al
        xor     bh, bh
        lodsb
        mov     [xlat_tab + bx], al     ; based/indexed store
        jmp     .next
.done:  pop     es
        PROC_LEAVE 2

; -----------------------------------------------------------------------------
; TranslateBlock(addr, length) - translates every byte through xlat_tab (XLAT)
; -----------------------------------------------------------------------------
TranslateBlock:
        PROC_ENTER
        push    es
        push    cs
        pop     es
        mov     si, [bp+6]
        mov     di, si
        mov     cx, [bp+4]
        mov     bx, xlat_tab
.l:     lodsb
        xlat
        stosb
        loop    .l
        pop     es
        PROC_LEAVE 4

; -----------------------------------------------------------------------------
; GetBiosFont - asks the BIOS (INT 10h AX=1130h) for the ROM 8x8 font pointer
; -----------------------------------------------------------------------------
GetBiosFont:
        PROC_ENTER
        push    es
        push    bp
        mov     ax, 1130h
        mov     bh, 03h
        int     10h
        mov     ax, bp
        mov     dx, es
        pop     bp
        pop     es
        mov     [font_off], ax
        mov     [font_seg], dx
        PROC_LEAVE 0

; -----------------------------------------------------------------------------
; SetPalette - loads our 16 colours into the VGA DAC (INT 10h AX=1012h)
; -----------------------------------------------------------------------------
SetPalette:
        PROC_ENTER
        push    es
        push    cs
        pop     es
        mov     dx, palette
        xor     bx, bx
        mov     cx, 16
        mov     ax, 1012h
        int     10h
        pop     es
        PROC_LEAVE 0

; =============================================================================
;  MODULES 7 and 8 - KEYBOARD AND TIMER INTERRUPT HANDLERS
; =============================================================================
; InstallHandlers - save old INT 09h / INT 08h vectors, install ours and set
;                   the PIT to about 30 Hz.
InstallHandlers:
        PROC_ENTER
        push    es
        mov     ax, 3509h               ; get vector 09h -> ES:BX
        int     21h
        mov     [old_kbd], bx
        mov     [old_kbd+2], es
        mov     ax, 3508h               ; get vector 08h
        int     21h
        mov     [old_timer], bx
        mov     [old_timer+2], es
        pop     es
        mov     dx, KeyboardISR
        mov     ax, 2509h               ; set vector 09h -> DS:DX
        int     21h
        mov     dx, TimerISR
        mov     ax, 2508h
        int     21h
        cli
        mov     al, 36h                 ; channel 0, lo/hi byte, mode 3
        out     43h, al
        mov     ax, TIMER_DIV
        out     40h, al
        mov     al, ah
        out     40h, al
        sti
        PROC_LEAVE 0

; RemoveHandlers - the one and only exit path: restores PIT rate and vectors.
RemoveHandlers:
        PROC_ENTER
        cli
        mov     al, 36h
        out     43h, al
        xor     al, al                  ; divisor 0 = 65536 = 18.2 Hz
        out     40h, al
        out     40h, al
        sti
        push    ds
        lds     dx, [old_timer]
        mov     ax, 2508h
        int     21h
        pop     ds
        push    ds
        lds     dx, [old_kbd]
        mov     ax, 2509h
        int     21h
        pop     ds
        PROC_LEAVE 0

; -----------------------------------------------------------------------------
; KeyboardISR (INT 09h)
;   Reads the scan code from port 60h, keeps a 128-byte table of held keys and
;   a second table of 'new key press' events, ignores the E0h prefix and the
;   fake shift codes that go with it, sends EOI and returns with IRET.
; -----------------------------------------------------------------------------
KeyboardISR:
        push    ax
        push    bx
        push    ds
        push    cs
        pop     ds
        in      al, 60h
        cmp     al, 0E0h                ; extended prefix: remember, ignore
        je      .prefix
        cmp     al, 0E1h
        je      .prefix
        mov     ah, [kb_ext]
        mov     byte [kb_ext], 0
        mov     bl, al
        and     bl, 7Fh                 ; key number without the release bit
        xor     bh, bh
        or      ah, ah
        jz      .real_key
        cmp     bl, 2Ah                 ; fake shift that follows E0h
        je      .done
        cmp     bl, 36h
        je      .done
.real_key:
        test    al, 80h
        jnz     .release
        cmp     byte [key_state + bx], 0
        jne     .done                   ; typematic repeat: not a new press
        mov     byte [key_state + bx], 1
        mov     byte [key_hit + bx], 1
        jmp     short .done
.release:
        mov     byte [key_state + bx], 0
        jmp     short .done
.prefix:
        mov     byte [kb_ext], 1
.done:
        mov     al, 20h                 ; end of interrupt
        out     20h, al
        pop     ds
        pop     bx
        pop     ax
        iret

; -----------------------------------------------------------------------------
; TimerISR (INT 08h)
;   Counts ticks for the game and chains to the original BIOS handler at its
;   normal 18.2 Hz rate (16-bit accumulator), so the DOS clock stays correct.
; -----------------------------------------------------------------------------
TimerISR:
        push    ax
        push    ds
        push    cs
        pop     ds
        inc     word [tick_counter]
        mov     ax, [tick_acc]
        add     ax, TIMER_DIV
        mov     [tick_acc], ax
        jc      .chain
        mov     al, 20h                 ; not a BIOS tick: do the EOI ourselves
        out     20h, al
        pop     ds
        pop     ax
        iret
.chain:
        pop     ds
        pop     ax
        jmp     far [cs:old_timer]      ; BIOS handler does EOI and IRET

; WaitTick - waits until the tick counter changes; sets tick_delta
WaitTick:
        PROC_ENTER
.wait:  mov     ax, [tick_counter]
        cmp     ax, [last_tick]
        je      .wait
        mov     bx, ax
        sub     bx, [last_tick]
        mov     [tick_delta], bx
        mov     [last_tick], ax
        PROC_LEAVE 0

; ConsumeKey(scan) -> AX = 1 if the key was newly pressed since the last call
ConsumeKey:
        FUNC_ENTER
        mov     bx, [bp+4]
        xor     ax, ax
        cmp     byte [key_hit + bx], 0
        je      .no
        mov     byte [key_hit + bx], 0
        mov     ax, 1
.no:    FUNC_LEAVE 2

; FlushKeys - forget all pending key presses
FlushKeys:
        PROC_ENTER
        push    es
        push    cs
        pop     es
        mov     di, key_hit
        mov     cx, 128
        xor     al, al
        rep     stosb
        pop     es
        PROC_LEAVE 0

; =============================================================================
;  MODULES 2, 4, 5 - VIDEO, SPRITES, FRAME BUFFER
;  All drawing goes into the off-screen frame buffer (segment [fb_seg]).
; =============================================================================

; PutPixel(x, y, colour)
;   offset = y*320 + x  computed with shifts (y*256 + y*64 + x)
PutPixel:
        PROC_ENTER
        mov     ax, [bp+8]              ; x
        cmp     ax, SCREEN_W
        jae     .out                    ; unsigned: also rejects negatives
        mov     bx, [bp+6]              ; y
        cmp     bx, SCREEN_H
        jae     .out
        mov     di, bx
        shl     di, 8
        shl     bx, 6
        add     di, bx
        add     di, ax
        push    es
        mov     es, [fb_seg]
        mov     al, [bp+4]
        mov     [es:di], al
        pop     es
.out:   PROC_LEAVE 6

; FillRect(x, y, w, h, colour) - clipped to the right and bottom edges
FillRect:
        PROC_ENTER
        mov     ax, [bp+10]             ; y
        mov     di, ax
        shl     di, 8
        shl     ax, 6
        add     di, ax
        add     di, [bp+12]             ; + x
        mov     ax, [bp+8]              ; w
        mov     bx, [bp+12]
        add     bx, ax
        cmp     bx, SCREEN_W
        jbe     .w_ok
        mov     ax, SCREEN_W
        sub     ax, [bp+12]
.w_ok:  mov     dx, ax                  ; dx = clipped width
        mov     cx, [bp+6]              ; h
        mov     bx, [bp+10]
        add     bx, cx
        cmp     bx, SCREEN_H
        jbe     .h_ok
        mov     cx, SCREEN_H
        sub     cx, [bp+10]
.h_ok:  jcxz    .done
        or      dx, dx
        jz      .done
        push    es
        mov     es, [fb_seg]
        mov     al, [bp+4]
        mov     bx, SCREEN_W
        sub     bx, dx                  ; distance to next row start
.row:   push    cx
        mov     cx, dx
        rep     stosb
        pop     cx
        add     di, bx
        loop    .row
        pop     es
.done:  PROC_LEAVE 10

; ClearFrame - block fill of the whole frame buffer with the sky colour
ClearFrame:
        PROC_ENTER
        push    es
        mov     es, [fb_seg]
        xor     di, di
        mov     ax, (COL_SKY << 8) | COL_SKY
        mov     cx, 32000
        rep     stosw
        pop     es
        PROC_LEAVE 0

; Present - copy the frame buffer to video memory (A000h) with one REP MOVSW
Present:
        PROC_ENTER
        mov     dx, 3DAh                ; wait for vertical retrace: no tearing
.w1:    in      al, dx
        test    al, 08h
        jnz     .w1
.w2:    in      al, dx
        test    al, 08h
        jz      .w2
        push    ds
        push    es
        mov     ax, [fb_seg]
        mov     ds, ax
        mov     ax, 0A000h
        mov     es, ax
        xor     si, si
        xor     di, di
        mov     cx, 32000
        rep     movsw
        pop     es
        pop     ds
        PROC_LEAVE 0

; DrawTile(x, y, code) - 16x16 opaque tile, clipped left and right.
;   source address = tile_gfx + code*256 (based addressing)
DrawTile:
        PROC_ENTER
        push    es
        mov     es, [fb_seg]
        mov     bx, [bp+4]
        mov     bh, bl
        xor     bl, bl                  ; bx = code * 256
        add     bx, tile_gfx
        mov     ax, [bp+8]              ; x
        xor     dx, dx                  ; first visible column c0
        cmp     ax, 0
        jge     .l_ok
        mov     dx, ax
        neg     dx
.l_ok:  mov     cx, SCREEN_W
        sub     cx, ax
        cmp     cx, 16
        jle     .r_ok
        mov     cx, 16
.r_ok:  sub     cx, dx                  ; visible width
        jle     .done
        mov     di, [bp+6]              ; y
        mov     si, di
        shl     di, 8
        shl     si, 6
        add     di, si
        add     di, ax
        add     di, dx                  ; di = y*320 + x + c0
        mov     si, bx
        add     si, dx                  ; si = tile row 0 + c0
        mov     ax, SCREEN_W
        sub     ax, cx                  ; destination step to next row
        mov     bx, 16
        sub     bx, cx                  ; source step to next row
        mov     dx, 16
.row:   push    cx
        rep     movsb
        pop     cx
        add     di, ax
        add     si, bx
        dec     dx
        jnz     .row
.done:  pop     es
        PROC_LEAVE 6

; DrawSprite(x, y, bitmap, flags)
;   flags bit0 = mirror (face left), bit1 = tall (16x32).  Colour 0 is
;   transparent.  Clips against all four screen edges.
DrawSprite:
        PROC_ENTER
        sub     sp, 6                   ; locals: [bp-14]=width [bp-16]=c0 [bp-18]=rows
        mov     cx, 16
        test    word [bp+4], 2
        jz      .h_ok
        mov     cx, 32
.h_ok:  mov     ax, [bp+8]              ; y
        xor     dx, dx                  ; first visible row r0
        cmp     ax, 0
        jge     .t_ok
        mov     dx, ax
        neg     dx
.t_ok:  mov     bx, SCREEN_H
        sub     bx, ax                  ; rows available below y
        cmp     bx, cx
        jge     .b_ok
        mov     cx, bx
.b_ok:  sub     cx, dx                  ; rows to draw
        jg      ..@sk1
        jmp     .done
..@sk1:
        mov     [bp-18], cx
        mov     ax, [bp+8]
        add     ax, dx                  ; y + r0
        mov     di, ax
        shl     di, 8
        shl     ax, 6
        add     di, ax
        mov     si, dx
        shl     si, 4
        add     si, [bp+6]              ; bitmap + r0*16
        mov     ax, [bp+10]             ; x
        xor     dx, dx                  ; first visible column c0
        cmp     ax, 0
        jge     .l_ok
        mov     dx, ax
        neg     dx
.l_ok:  mov     cx, SCREEN_W
        sub     cx, ax
        cmp     cx, 16
        jle     .r_ok
        mov     cx, 16
.r_ok:  sub     cx, dx                  ; visible width
        jle     .done
        mov     [bp-14], cx
        mov     [bp-16], dx
        add     di, ax
        add     di, dx
        push    es
        mov     es, [fb_seg]
        mov     dx, [bp-18]             ; row counter
.row:   mov     cx, [bp-14]
        push    si
        test    word [bp+4], 1
        jnz     .mir
        add     si, [bp-16]
.px:    mov     al, [si]
        inc     si
        or      al, al
        jz      .skip
        mov     [es:di], al
.skip:  inc     di
        loop    .px
        jmp     short .rowend
.mir:   add     si, 15
        sub     si, [bp-16]
.mpx:   mov     al, [si]
        dec     si
        or      al, al
        jz      .mskip
        mov     [es:di], al
.mskip: inc     di
        loop    .mpx
.rowend:
        pop     si
        add     si, 16
        add     di, SCREEN_W
        sub     di, [bp-14]
        dec     dx
        jnz     .row
        pop     es
.done:  PROC_LEAVE 8

; DrawChar(x, y, ch, colour, scale) - 8x8 BIOS ROM font glyph.
;   scale 1 is drawn straight into the buffer; larger scales use FillRect.
DrawChar:
        PROC_ENTER
        cmp     word [bp+4], 1
        jne     .scaled
        mov     ax, [bp+10]             ; y
        mov     di, ax
        shl     di, 8
        shl     ax, 6
        add     di, ax
        add     di, [bp+12]             ; + x
        mov     si, [font_off]
        mov     ax, [bp+8]
        shl     ax, 3
        add     si, ax                  ; glyph address in the ROM font
        mov     bl, [bp+6]              ; colour
        mov     bh, 8                   ; rows
        push    ds
        push    es
        mov     es, [fb_seg]
        mov     ds, [font_seg]          ; DS now points at the ROM font
.g_row: lodsb
        mov     dx, di
        mov     cx, 8
.g_px:  shl     al, 1
        jnc     .g_clr
        mov     [es:di], bl
.g_clr: inc     di
        loop    .g_px
        mov     di, dx
        add     di, SCREEN_W
        dec     bh
        jnz     .g_row
        pop     es
        pop     ds
        jmp     .done
.scaled:
        mov     si, [font_off]          ; copy the glyph into glyph_buf
        mov     ax, [bp+8]
        shl     ax, 3
        add     si, ax
        mov     ax, [font_seg]
        mov     di, glyph_buf
        push    ds
        push    es
        push    cs
        pop     es
        mov     ds, ax
        mov     cx, 8
        rep     movsb
        pop     es
        pop     ds
        mov     di, [bp+10]             ; current pixel row y
        xor     bx, bx                  ; glyph row
.s_row: mov     dl, [glyph_buf + bx]
        mov     si, [bp+12]             ; current pixel column x
        mov     cx, 8
.s_col: shl     dl, 1
        jnc     .s_skip
        push    si
        push    di
        push    word [bp+4]
        push    word [bp+4]
        push    word [bp+6]
        call    FillRect
.s_skip:
        add     si, [bp+4]
        loop    .s_col
        add     di, [bp+4]
        inc     bx
        cmp     bx, 8
        jb      .s_row
.done:  PROC_LEAVE 10

; DrawString(x, y, string, colour, scale) - zero-terminated string
DrawString:
        PROC_ENTER
        mov     si, [bp+8]
        mov     bx, [bp+12]             ; running x
.next:  mov     al, [si]
        inc     si
        or      al, al
        jz      .done
        xor     ah, ah
        push    bx
        push    word [bp+10]
        push    ax
        push    word [bp+6]
        push    word [bp+4]
        call    DrawChar
        mov     ax, [bp+4]
        shl     ax, 3
        add     bx, ax
        jmp     .next
.done:  PROC_LEAVE 10

; DrawNumber(x, y, low, high, digits, colour)
;   32-bit value high:low is converted by repeated division by 10; the
;   remainders are pushed on the stack and popped in reverse order.
DrawNumber:
        PROC_ENTER
        mov     si, [bp+8]              ; high word
        mov     di, [bp+10]             ; low word
        mov     cx, [bp+6]              ; number of digits
        mov     bx, 10
.div:   xor     dx, dx
        mov     ax, si
        div     bx                      ; high / 10
        mov     si, ax
        mov     ax, di
        div     bx                      ; (remainder:low) / 10
        mov     di, ax
        push    dx                      ; one decimal digit
        loop    .div
        mov     cx, [bp+6]
        mov     bx, [bp+14]             ; x
.out:   pop     ax
        add     al, '0'
        xor     ah, ah
        push    bx
        push    word [bp+12]
        push    ax
        push    word [bp+4]
        push    word 1
        call    DrawChar
        add     bx, 8
        loop    .out
        PROC_LEAVE 12

; ColourTest - Module 2 test screen: every palette colour as a swatch
ColourTest:
        PROC_ENTER
        RECT    0, 0, SCREEN_W, SCREEN_H, COL_BLACK
        xor     si, si
.sw:    mov     ax, si
        and     ax, 7
        mov     cl, 5
        shl     ax, cl
        add     ax, 32                  ; x = 32 + (i mod 8) * 32
        push    ax
        mov     ax, si
        shr     ax, 3
        mov     cl, 5
        shl     ax, cl
        add     ax, 40                  ; y = 40 + (i div 8) * 32
        push    ax
        push    word 28
        push    word 28
        push    si
        call    FillRect
        inc     si
        cmp     si, 16
        jb      .sw
        TEXT    80, 8, str_coltest, COL_WHITE
        PROC_LEAVE 0

; =============================================================================
;  MODULE 3 - LEVEL MAP ACCESS
; =============================================================================
; GetTile(px, py) -> AX = tile code at world pixel position.
;   Outside the level on the left/right counts as solid wall (code 1); above
;   or below the map counts as sky (code 0) so that pits really are pits.
GetTile:
        FUNC_ENTER
        mov     bx, [bp+6]              ; px
        cmp     bx, WORLD_W
        jae     .wall                   ; negative or beyond the last column
        mov     ax, [bp+4]              ; py
        cmp     ax, 0
        jl      .sky
        cmp     ax, MAP_H * TILE_SIZE
        jge     .sky
        shr     ax, 4                   ; row
        mov     dx, ax
        shl     ax, 6                   ; row * 64
        shl     dx, 2                   ; row * 4
        sub     ax, dx                  ; row * 60
        shr     bx, 4                   ; column
        add     bx, ax
        mov     al, [work_map + bx]     ; indexed addressing
        xor     ah, ah
        jmp     short .out
.wall:  mov     ax, 1
        jmp     short .out
.sky:   xor     ax, ax
.out:   FUNC_LEAVE 4

; SetTile(col, row, code) - writes the working copy of the map
SetTile:
        PROC_ENTER
        mov     bx, [bp+8]              ; column
        cmp     bx, MAP_W
        jae     .out
        mov     ax, [bp+6]              ; row
        cmp     ax, MAP_H
        jae     .out
        mov     dx, ax
        shl     ax, 6
        shl     dx, 2
        sub     ax, dx
        add     bx, ax
        mov     al, [bp+4]
        mov     [work_map + bx], al
.out:   PROC_LEAVE 6

; IsSolid(px, py) -> AX = 1 if the tile is solid (codes 1..10)
IsSolid:
        FUNC_ENTER
        push    word [bp+6]
        push    word [bp+4]
        call    GetTile
        cmp     ax, TILE_GROUND
        jb      .no
        cmp     ax, TILE_STAIR
        ja      .no
        mov     ax, 1
        jmp     short .out
.no:    xor     ax, ax
.out:   FUNC_LEAVE 4

; SolidColumn(px, y, h) -> AX = 1 if any tile on the vertical line x = px
;   between y and y+h-1 is solid (samples every 15 pixels).
SolidColumn:
        FUNC_ENTER
        mov     si, [bp+6]              ; t = y
        mov     di, si
        add     di, [bp+4]
        dec     di                      ; last = y + h - 1
.l:     cmp     si, di
        jge     .last
        push    word [bp+8]
        push    si
        call    IsSolid
        or      ax, ax
        jnz     .out
        add     si, 15
        jmp     .l
.last:  push    word [bp+8]
        push    di
        call    IsSolid
.out:   FUNC_LEAVE 6

; RectOverlap(x1, y1, w1, h1, x2, y2, w2, h2) -> AX = 1 if rectangles overlap
RectOverlap:
        FUNC_ENTER
        xor     ax, ax
        mov     bx, [bp+18]             ; x1
        add     bx, [bp+14]             ; x1 + w1
        cmp     [bp+10], bx             ; x2 >= x1 + w1 ?
        jge     .out
        mov     bx, [bp+10]
        add     bx, [bp+6]              ; x2 + w2
        cmp     [bp+18], bx             ; x1 >= x2 + w2 ?
        jge     .out
        mov     bx, [bp+16]             ; y1
        add     bx, [bp+12]             ; y1 + h1
        cmp     [bp+8], bx              ; y2 >= y1 + h1 ?
        jge     .out
        mov     bx, [bp+8]
        add     bx, [bp+4]              ; y2 + h2
        cmp     [bp+16], bx             ; y1 >= y2 + h2 ?
        jge     .out
        mov     ax, 1
.out:   FUNC_LEAVE 16

; =============================================================================
;  MODULE 13 (part) - SCORE, COINS, LIVES
; =============================================================================
; AddScore(points) - 32-bit score with ADD/ADC, clamped to 999,999
AddScore:
        PROC_ENTER
        mov     ax, [bp+4]
        add     [score_lo], ax
        adc     word [score_hi], 0
        cmp     word [score_hi], MAX_SCORE_HI
        jb      .out
        ja      .clamp
        cmp     word [score_lo], MAX_SCORE_LO
        jbe     .out
.clamp: mov     word [score_hi], MAX_SCORE_HI
        mov     word [score_lo], MAX_SCORE_LO
.out:   PROC_LEAVE 2

; AddLife - one extra life, never more than 99
AddLife:
        PROC_ENTER
        cmp     word [lives], MAX_LIVES
        jae     .out
        inc     word [lives]
.out:   PROC_LEAVE 0

; AddCoin - coins +1; the 100th coin gives a life and resets the counter
AddCoin:
        PROC_ENTER
        inc     word [coins]
        cmp     word [coins], 100
        jb      .out
        mov     word [coins], 0
        call    AddLife
.out:   PROC_LEAVE 0

; =============================================================================
;  MODULE 4 helper - fixed point
; =============================================================================
; AddFixed(address, velocity)
;   Adds a signed 8.8 velocity to the 16.8 position stored at 'address':
;   word 0 = fraction (in the high byte), word 1 = whole pixels.
AddFixed:
        PROC_ENTER
        mov     bx, [bp+6]
        mov     ax, [bp+4]
        mov     dx, ax
        sar     dx, 8                   ; whole part, sign extended
        shl     ax, 8                   ; fraction into the high byte
        add     [bx], ax
        adc     [bx+2], dx
        PROC_LEAVE 4

; =============================================================================
;  MODULE 9 - PLAYER MOVEMENT AND PHYSICS
; =============================================================================
UpdateMario:
        PROC_ENTER
        ; remember where the feet were (for the stomp test)
        mov     ax, [mario_y]
        add     ax, [mario_h]
        mov     [mario_prev_feet], ax

        ; ---------------------------------------------- horizontal speed
        mov     bx, WALK_MAX
        cmp     byte [key_state + KEY_LSHIFT], 0
        je      .max_ok
        mov     bx, RUN_MAX
.max_ok:
        mov     al, [key_state + KEY_RIGHT]
        mov     ah, [key_state + KEY_LEFT]
        cmp     al, ah
        je      .friction               ; none or both keys: slow down
        or      al, al
        jz      .go_left
        mov     word [mario_facing], 1
        mov     ax, [mario_vx]
        cmp     ax, 0
        jl      .r_brake
        add     ax, ACCEL
        jmp     short .r_clamp
.r_brake:
        add     ax, BRAKE
.r_clamp:
        cmp     ax, bx
        jle     .vx_store
        mov     ax, bx
        jmp     short .vx_store
.go_left:
        mov     word [mario_facing], 0
        neg     bx
        mov     ax, [mario_vx]
        cmp     ax, 0
        jg      .l_brake
        sub     ax, ACCEL
        jmp     short .l_clamp
.l_brake:
        sub     ax, BRAKE
.l_clamp:
        cmp     ax, bx
        jge     .vx_store
        mov     ax, bx
        jmp     short .vx_store
.friction:
        mov     ax, [mario_vx]
        cmp     ax, 0
        jg      .f_pos
        jl      .f_neg
        jmp     short .vx_store
.f_pos: sub     ax, FRICTION
        jge     .vx_store
        xor     ax, ax
        jmp     short .vx_store
.f_neg: add     ax, FRICTION
        jle     .vx_store
        xor     ax, ax
.vx_store:
        mov     [mario_vx], ax

        ; ---------------------------------------------- gravity and jump
        mov     ax, [mario_vy]
        add     ax, GRAVITY
        cmp     ax, MAX_FALL
        jle     .g_ok
        mov     ax, MAX_FALL
.g_ok:  cmp     byte [key_state + KEY_SPACE], 0
        je      .no_jump
        cmp     word [mario_ground], 0
        je      .no_jump                ; no double jump
        mov     ax, JUMP_V
        mov     word [mario_ground], 0
        jmp     short .vy_store
.no_jump:
        cmp     ax, 0
        jge     .vy_store               ; falling: nothing to cut
        cmp     byte [key_state + KEY_SPACE], 0
        jne     .vy_store               ; still holding: full jump
        cmp     ax, JUMP_CUT
        jge     .vy_store
        mov     ax, JUMP_CUT            ; released early: short hop
.vy_store:
        mov     [mario_vy], ax

        ; ---------------------------------------------- move horizontally
        push    word mario_xl
        push    word [mario_vx]
        call    AddFixed
        mov     ax, [mario_vx]
        cmp     ax, 0
        je      .h_done
        jl      .h_left
        mov     bx, [mario_x]
        add     bx, 13                  ; right edge of the hit box
        push    bx
        push    word [mario_y]
        push    word [mario_h]
        call    SolidColumn
        or      ax, ax
        jz      .h_done
        mov     bx, [mario_x]
        add     bx, 13
        shr     bx, 4
        shl     bx, 4
        sub     bx, 14                  ; put him against the wall
        mov     [mario_x], bx
        mov     word [mario_xl], 0
        mov     word [mario_vx], 0
        jmp     short .h_done
.h_left:
        mov     bx, [mario_x]
        add     bx, 2                   ; left edge of the hit box
        push    bx
        push    word [mario_y]
        push    word [mario_h]
        call    SolidColumn
        or      ax, ax
        jz      .h_done
        mov     bx, [mario_x]
        add     bx, 2
        shr     bx, 4
        inc     bx
        shl     bx, 4
        sub     bx, 2
        mov     [mario_x], bx
        mov     word [mario_xl], 0
        mov     word [mario_vx], 0
.h_done:
        cmp     word [mario_x], WORLD_W - 16    ; right end of the level
        jle     .x_ok
        mov     word [mario_x], WORLD_W - 16
        mov     word [mario_xl], 0
        mov     word [mario_vx], 0
.x_ok:
        ; ---------------------------------------------- move vertically
        push    word mario_yl
        push    word [mario_vy]
        call    AddFixed
        cmp     word [mario_vy], 0
        jl      .v_up
        ; falling or standing: is the pixel row just below the feet solid?
        mov     cx, [mario_y]
        add     cx, [mario_h]           ; cx = feet
        mov     si, [mario_x]
        add     si, 2
        push    si
        push    cx
        call    IsSolid
        or      ax, ax
        jnz     .landed
        mov     si, [mario_x]
        add     si, 13
        push    si
        push    cx
        call    IsSolid
        or      ax, ax
        jnz     .landed
        mov     word [mario_ground], 0
        jmp     .v_done
.landed:
        mov     bx, cx
        shr     bx, 4
        shl     bx, 4                   ; top of the tile row
        sub     bx, [mario_h]
        mov     [mario_y], bx
        mov     word [mario_yl], 0
        mov     word [mario_vy], 0
        mov     word [mario_ground], 1
        mov     word [mario_chain], 0   ; landing ends the stomp chain
        jmp     .v_done
.v_up:
        mov     word [mario_ground], 0
        mov     si, [mario_x]
        add     si, 2
        push    si
        push    word [mario_y]
        call    IsSolid
        or      ax, ax
        jnz     .bump
        mov     si, [mario_x]
        add     si, 13
        push    si
        push    word [mario_y]
        call    IsSolid
        or      ax, ax
        jnz     .bump
        jmp     .v_done
.bump:  mov     ax, [mario_x]
        add     ax, 8                   ; centre of his head
        push    ax
        push    word [mario_y]
        call    TriggerBlock
        mov     bx, [mario_y]
        shr     bx, 4
        inc     bx
        shl     bx, 4                   ; just under the tile
        mov     [mario_y], bx
        mov     word [mario_yl], 0
        mov     word [mario_vy], 0
.v_done:
        ; walking animation counter
        cmp     word [mario_ground], 0
        je      .anim_done
        cmp     word [mario_vx], 0
        je      .anim_done
        inc     word [mario_anim]
.anim_done:
        PROC_LEAVE 0

; =============================================================================
;  MODULE 6 - CAMERA AND SCROLLING (rule of section 5.3)
; =============================================================================
UpdateCamera:
        PROC_ENTER
        mov     ax, [mario_x]
        sub     ax, [camera_x]          ; 1. screen_x
        cmp     ax, 160
        jle     .no_follow              ; 2. only follow past the middle
        mov     ax, [mario_x]
        sub     ax, 160                 ;    new camera
        cmp     ax, MAX_CAM
        jle     .cap_ok                 ; 3. limit to the last position
        mov     ax, MAX_CAM
.cap_ok:
        cmp     ax, [camera_x]
        jle     .no_follow              ; 4. never move back
        mov     [camera_x], ax
.no_follow:
        mov     ax, [mario_x]           ; 5. invisible wall on the left
        cmp     ax, [camera_x]
        jge     .done
        mov     ax, [camera_x]
        mov     [mario_x], ax
        mov     word [mario_xl], 0
        mov     word [mario_vx], 0
.done:  PROC_LEAVE 0

; =============================================================================
;  MODULE 12 - BLOCKS, COINS AND POWER-UPS
; =============================================================================
; TriggerBlock(px, py) - Mario's head hit the tile under (px, py)
TriggerBlock:
        PROC_ENTER
        push    word [bp+6]
        push    word [bp+4]
        call    GetTile
        mov     dx, [bp+6]
        shr     dx, 4                   ; dx = column
        mov     cx, [bp+4]
        shr     cx, 4                   ; cx = row
        cmp     ax, TILE_BRICK
        je      .brick
        cmp     ax, TILE_QCOIN
        je      .qcoin
        cmp     ax, TILE_QMUSH
        je      .qmush
        jmp     .out                    ; empty block / ground: nothing
.brick: cmp     word [mario_hp], 2
        jae     ..@sk2                    ; Small Mario: the brick stays
        jmp     .out
..@sk2:
        push    dx
        push    cx
        push    word TILE_SKY
        call    SetTile                 ; Super Mario breaks it
        push    word 50
        call    AddScore
        jmp     short .out
.qcoin: push    dx
        push    cx
        push    word TILE_EMPTY
        call    SetTile
        push    word 200
        call    AddScore
        call    AddCoin
        mov     ax, dx
        shl     ax, 4
        mov     [pop_x], ax
        mov     ax, cx
        dec     ax
        shl     ax, 4
        mov     [pop_y], ax
        mov     word [pop_timer], 14
        jmp     short .out
.qmush: push    dx
        push    cx
        push    word TILE_EMPTY
        call    SetTile
        mov     si, enemies + ENEMY_SLOTS * E_SIZE
        mov     bx, MUSH_SLOTS
.find:  cmp     byte [si + E_TYPE], ET_NONE
        je      .spawn
        add     si, E_SIZE
        dec     bx
        jnz     .find
        jmp     short .out
.spawn: mov     byte [si + E_TYPE], ET_MUSHROOM
        mov     byte [si + E_STATE], EST_WALK
        mov     ax, dx
        shl     ax, 4
        mov     [si + E_X], ax          ; appears on top of its block
        mov     ax, cx
        dec     ax
        shl     ax, 4
        mov     [si + E_Y], ax
        mov     word [si + E_XL], 0
        mov     word [si + E_YL], 0
        mov     word [si + E_VX], MUSH_SPD
        mov     word [si + E_VY], 0
        mov     byte [si + E_TIMER], 0
        mov     byte [si + E_GRACE], 0
.out:   PROC_LEAVE 4

; ScanTiles - looks at every tile under Mario's hit box: collects coins
;             (+200, coins+1) and detects the flag pole.
ScanTiles:
        PROC_ENTER
        mov     ax, [mario_x]
        add     ax, 2
        shr     ax, 4
        mov     si, ax                  ; first column
        mov     ax, [mario_x]
        add     ax, 13
        shr     ax, 4
        mov     di, ax                  ; last column
        mov     ax, [mario_y]
        shr     ax, 4
        mov     bx, ax                  ; current row
        mov     ax, [mario_y]
        add     ax, [mario_h]
        dec     ax
        shr     ax, 4
        mov     dx, ax                  ; last row
.row:   mov     cx, si
.col:   mov     ax, cx
        shl     ax, 4
        push    ax
        mov     ax, bx
        shl     ax, 4
        push    ax
        call    GetTile
        cmp     ax, TILE_COIN
        jne     .pole
        push    cx
        push    bx
        push    word TILE_SKY
        call    SetTile
        push    word 200
        call    AddScore
        call    AddCoin
        jmp     short .next
.pole:  cmp     ax, TILE_POLE_FIRST
        jb      .next
        cmp     ax, TILE_POLE_LAST
        ja      .next
        mov     word [pole_hit], 1
        mov     [pole_col], cx
.next:  inc     cx
        cmp     cx, di
        jle     .col
        inc     bx
        cmp     bx, dx
        jle     .row
        PROC_LEAVE 0

; =============================================================================
;  MODULE 11 - ENEMIES, SHELLS AND MUSHROOMS
; =============================================================================
; UpdateEnemies - walks through the record table (indexed addressing)
UpdateEnemies:
        PROC_ENTER
        mov     si, enemies
        mov     cx, ENT_COUNT
.loop:  cmp     byte [si + E_TYPE], ET_NONE
        je      .next
        push    si
        call    UpdateEntity
.next:  add     si, E_SIZE
        loop    .loop
        PROC_LEAVE 0

; MoveEntity(record) -> AX flags: bit0 hit a wall, bit1 on ground, bit2 fell out
;   Gravity, horizontal move with wall test, vertical move with floor test.
MoveEntity:
        FUNC_ENTER
        mov     bx, [bp+4]
        xor     dx, dx                  ; dx collects the flags
        mov     ax, [bx + E_VY]
        add     ax, GRAVITY
        cmp     ax, MAX_FALL
        jle     .g_ok
        mov     ax, MAX_FALL
.g_ok:  mov     [bx + E_VY], ax
        lea     ax, [bx + E_XL]
        push    ax
        push    word [bx + E_VX]
        call    AddFixed
        mov     ax, [bx + E_VX]
        cmp     ax, 0
        je      .h_done
        jl      .h_left
        mov     ax, [bx + E_X]
        add     ax, 13
        push    ax
        push    word [bx + E_Y]
        push    word 16
        call    SolidColumn
        or      ax, ax
        jz      .h_done
        mov     ax, [bx + E_X]
        add     ax, 13
        shr     ax, 4
        shl     ax, 4
        sub     ax, 14
        mov     [bx + E_X], ax
        mov     word [bx + E_XL], 0
        or      dx, 1
        jmp     short .h_done
.h_left:
        mov     ax, [bx + E_X]
        add     ax, 2
        push    ax
        push    word [bx + E_Y]
        push    word 16
        call    SolidColumn
        or      ax, ax
        jz      .h_done
        mov     ax, [bx + E_X]
        add     ax, 2
        shr     ax, 4
        inc     ax
        shl     ax, 4
        sub     ax, 2
        mov     [bx + E_X], ax
        mov     word [bx + E_XL], 0
        or      dx, 1
.h_done:
        lea     ax, [bx + E_YL]
        push    ax
        push    word [bx + E_VY]
        call    AddFixed
        mov     cx, [bx + E_Y]
        add     cx, 16                  ; feet
        mov     ax, [bx + E_X]
        add     ax, 2
        push    ax
        push    cx
        call    IsSolid
        or      ax, ax
        jnz     .land
        mov     ax, [bx + E_X]
        add     ax, 13
        push    ax
        push    cx
        call    IsSolid
        or      ax, ax
        jz      .v_done
.land:  mov     ax, cx
        shr     ax, 4
        shl     ax, 4
        sub     ax, 16
        mov     [bx + E_Y], ax
        mov     word [bx + E_YL], 0
        mov     word [bx + E_VY], 0
        or      dx, 2
.v_done:
        cmp     word [bx + E_Y], 200
        jl      .out
        or      dx, 4
.out:   mov     ax, dx
        FUNC_LEAVE 2

; EntTouch(a, b) -> AX = 1 when two records are close enough to touch
EntTouch:
        FUNC_ENTER
        mov     si, [bp+6]
        mov     di, [bp+4]
        xor     ax, ax
        mov     bx, [si + E_X]
        sub     bx, [di + E_X]
        jge     .x_abs
        neg     bx
.x_abs: cmp     bx, 13
        jge     .out
        mov     bx, [si + E_Y]
        sub     bx, [di + E_Y]
        jge     .y_abs
        neg     bx
.y_abs: cmp     bx, 13
        jge     .out
        mov     ax, 1
.out:   FUNC_LEAVE 4

; UpdateEntity(record) - one frame of behaviour for a Goomba, Koopa, shell
;                        or mushroom (section 5.5 and 5.9)
UpdateEntity:
        PROC_ENTER
        mov     bx, [bp+4]
        ; far left of the camera -> removed
        mov     ax, [bx + E_X]
        mov     dx, [camera_x]
        sub     dx, 32
        cmp     ax, dx
        jge     ..@sk3
        jmp     .remove
..@sk3:
        cmp     byte [bx + E_GRACE], 0
        je      .no_grace
        dec     byte [bx + E_GRACE]
.no_grace:
        cmp     byte [bx + E_TYPE], ET_MUSHROOM
        je      .mushroom
        mov     al, [bx + E_STATE]
        cmp     al, EST_IDLE
        je      .idle
        cmp     al, EST_FLAT
        je      .flat
        cmp     al, EST_SHELL
        je      .shell
        jmp     .moving

.idle:  mov     ax, [bx + E_X]          ; wakes up one tile before the screen
        sub     ax, [camera_x]
        cmp     ax, SCREEN_W + 16
        jl      ..@sk4
        jmp     .done
..@sk4:
        mov     byte [bx + E_STATE], EST_WALK
        mov     ax, GOOMBA_SPD
        cmp     byte [bx + E_TYPE], ET_KOOPA
        jne     .spd
        mov     ax, KOOPA_SPD
.spd:   neg     ax                      ; starts walking left
        mov     [bx + E_VX], ax
        jmp     .done

.flat:  dec     byte [bx + E_TIMER]
        jz      ..@sk5
        jmp     .done
..@sk5:
        jmp     .remove

.shell: mov     word [bx + E_VX], 0     ; stationary shell just settles
        push    bx
        call    MoveEntity
        test    ax, 4
        jz      ..@sk6
        jmp     .remove
..@sk6:
        jmp     .done

.mushroom:
        push    bx
        call    MoveEntity
        test    ax, 4
        jz      ..@sk7
        jmp     .remove
..@sk7:
        test    ax, 1
        jnz     ..@sk8
        jmp     .done
..@sk8:
        neg     word [bx + E_VX]        ; bounce off the wall
        jmp     .done

.moving:
        push    bx
        call    MoveEntity
        mov     dx, ax                  ; dx = flags
        test    dx, 4
        jz      ..@sk9
        jmp     .remove
..@sk9:
        test    dx, 1
        jz      .no_wall
        neg     word [bx + E_VX]        ; turn around at walls
.no_wall:
        ; Koopa turns around at the edge of a platform
        test    dx, 2
        jz      .no_edge
        cmp     byte [bx + E_TYPE], ET_KOOPA
        jne     .no_edge
        cmp     byte [bx + E_STATE], EST_WALK
        jne     .no_edge
        mov     ax, [bx + E_X]
        cmp     word [bx + E_VX], 0
        jl      .e_left
        add     ax, 13
        jmp     short .e_probe
.e_left:
        add     ax, 2
.e_probe:
        push    ax
        mov     ax, [bx + E_Y]
        add     ax, 16
        push    ax
        call    IsSolid
        or      ax, ax
        jnz     .no_edge
        neg     word [bx + E_VX]
.no_edge:
        cmp     byte [bx + E_STATE], EST_SLIDE
        je      .sliding
        ; walking: turn around when we bump into another walking enemy
        mov     si, enemies
        mov     cx, ENEMY_SLOTS
.bump:  cmp     si, bx
        je      .bump_next
        cmp     byte [si + E_TYPE], ET_NONE
        je      .bump_next
        cmp     byte [si + E_STATE], EST_WALK
        jne     .bump_next
        push    bx
        push    si
        call    EntTouch
        or      ax, ax
        jz      .bump_next
        mov     ax, [si + E_X]          ; only if the other one is in front
        cmp     word [bx + E_VX], 0
        jl      .b_left
        cmp     ax, [bx + E_X]
        jle     .bump_next
        neg     word [bx + E_VX]
        jmp     short .bump_next
.b_left:
        cmp     ax, [bx + E_X]
        jge     .bump_next
        neg     word [bx + E_VX]
.bump_next:
        add     si, E_SIZE
        loop    .bump
        jmp     .done
.sliding:
        ; a sliding shell removes every walking enemy it touches: +500 each
        mov     si, enemies
        mov     cx, ENEMY_SLOTS
.kill:  cmp     si, bx
        je      .kill_next
        cmp     byte [si + E_TYPE], ET_NONE
        je      .kill_next
        cmp     byte [si + E_STATE], EST_WALK
        jne     .kill_next
        push    bx
        push    si
        call    EntTouch
        or      ax, ax
        jz      .kill_next
        mov     byte [si + E_TYPE], ET_NONE
        push    word 500
        call    AddScore
.kill_next:
        add     si, E_SIZE
        loop    .kill
        jmp     .done
.remove:
        mov     byte [bx + E_TYPE], ET_NONE
.done:  PROC_LEAVE 2

; StompEntity(record) - Mario landed on top of it (section 5.6)
StompEntity:
        PROC_ENTER
        mov     bx, [bp+4]
        cmp     byte [bx + E_TYPE], ET_GOOMBA
        jne     .koopa
        mov     byte [bx + E_STATE], EST_FLAT
        mov     byte [bx + E_TIMER], FLAT_FRAMES
        mov     word [bx + E_VX], 0
        jmp     short .points
.koopa: mov     byte [bx + E_STATE], EST_SHELL  ; walking Koopa or sliding shell
        mov     word [bx + E_VX], 0
        mov     byte [bx + E_GRACE], GRACE_FRAMES
.points:
        mov     si, [mario_chain]
        cmp     si, 10
        jae     .oneup                  ; 11th stomp in one jump: 1-UP
        shl     si, 1
        push    word [stomp_table + si]
        call    AddScore
        jmp     short .chain
.oneup: call    AddLife
.chain: inc     word [mario_chain]
        mov     word [mario_ground], 0
        mov     ax, STOMP_BOUNCE
        cmp     byte [key_state + KEY_SPACE], 0
        je      .bounce
        mov     ax, BOUNCE_HELD         ; jump key held = higher bounce
.bounce:
        mov     [mario_vy], ax
        PROC_LEAVE 2

; HurtMario - Super Mario shrinks (2 s invulnerable), Small Mario dies
HurtMario:
        PROC_ENTER
        cmp     word [mario_hp], 2
        jb      .die
        mov     word [mario_hp], 1
        mov     word [mario_form], 0
        add     word [mario_y], 16      ; feet stay where they are
        mov     word [mario_h], 16
        mov     word [mario_invuln], INVULN_FRAMES
        jmp     short .out
.die:   mov     word [mario_dead], 1
.out:   PROC_LEAVE 0

; ResolveEntities - Mario against enemies, shells and mushrooms (step 5)
ResolveEntities:
        PROC_ENTER
        mov     si, enemies
        mov     cx, ENT_COUNT
.loop:  cmp     byte [si + E_TYPE], ET_NONE
        jne     ..@sk10
        jmp     .next
..@sk10:
        mov     ax, [mario_x]           ; entity rectangle overlap test
        add     ax, 2
        push    ax
        push    word [mario_y]
        push    word 12
        push    word [mario_h]
        mov     ax, [si + E_X]
        add     ax, 2
        push    ax
        push    word [si + E_Y]
        push    word 12
        push    word 16
        call    RectOverlap
        or      ax, ax
        jnz     ..@sk11
        jmp     .next
..@sk11:
        cmp     byte [si + E_TYPE], ET_MUSHROOM
        je      .mushroom
        cmp     byte [si + E_STATE], EST_WALK
        jae     ..@sk12                   ; still idle (off screen)
        jmp     .next
..@sk12:
        cmp     byte [si + E_STATE], EST_FLAT
        jne     ..@sk13
        jmp     .next
..@sk13:
        cmp     byte [si + E_STATE], EST_SHELL
        jb      .live
        cmp     byte [si + E_GRACE], 0  ; shells ignore Mario right after a kick
        jne     .next
        cmp     byte [si + E_STATE], EST_SHELL
        je      .kick
.live:  cmp     word [mario_vy], 0      ; stomp: falling and feet were high
        jle     .no_stomp
        mov     ax, [si + E_Y]
        add     ax, 8
        cmp     [mario_prev_feet], ax
        jg      .no_stomp
        push    si
        call    StompEntity
        jmp     short .next
.no_stomp:
        cmp     word [mario_invuln], 0
        jne     .next                   ; blinking: contact does nothing
        call    HurtMario
        jmp     short .next
.kick:  push    word 400                ; touch a stationary shell: kick it
        call    AddScore
        mov     byte [si + E_STATE], EST_SLIDE
        mov     byte [si + E_GRACE], GRACE_FRAMES
        mov     ax, [si + E_X]
        cmp     ax, [mario_x]
        jl      .kick_left              ; shell is left of Mario: slides left
        mov     word [si + E_VX], SHELL_SPD
        jmp     short .next
.kick_left:
        mov     word [si + E_VX], -SHELL_SPD
        jmp     short .next
.mushroom:
        push    word 1000
        call    AddScore
        mov     byte [si + E_TYPE], ET_NONE
        cmp     word [mario_hp], 2
        jae     .next                   ; already Super: points only
        mov     word [mario_hp], 2
        mov     word [mario_form], 1
        sub     word [mario_y], 16      ; keep the feet fixed
        mov     word [mario_h], 32
.next:  add     si, E_SIZE
        dec     cx
        jz      ..@sk14
        jmp     .loop
..@sk14:
        PROC_LEAVE 0

; =============================================================================
;  RENDERING (frame steps 9 and 10)
; =============================================================================
; DrawMap(camera) - 21 columns starting at camera/16, shifted by camera mod 16
DrawMap:
        PROC_ENTER
        mov     ax, [bp+4]
        mov     dx, ax
        shr     ax, 4                   ; first column
        and     dx, 15                  ; pixel offset of that column
        mov     di, ax                  ; di = world column
        xor     si, si                  ; si = screen column 0..20
.col:   cmp     di, MAP_W
        jae     .done
        mov     bx, work_map + MAP_W    ; start at row 1 (row 0 is the HUD)
        add     bx, di
        mov     cx, 1                   ; cx = row
.row:   mov     al, [bx]
        or      al, al
        jz      .skip                   ; sky is already in the buffer
        mov     ax, si
        shl     ax, 4
        sub     ax, dx
        push    ax
        mov     ax, cx
        shl     ax, 4
        push    ax
        xor     ah, ah
        mov     al, [bx]
        push    ax
        call    DrawTile
.skip:  add     bx, MAP_W
        inc     cx
        cmp     cx, MAP_H
        jb      .row
        inc     si
        inc     di
        cmp     si, 21
        jb      .col
.done:  PROC_LEAVE 2

; DrawEntities(camera)
DrawEntities:
        PROC_ENTER
        mov     si, enemies
        mov     cx, ENT_COUNT
.loop:  cmp     byte [si + E_TYPE], ET_NONE
        je      .next
        mov     ax, [si + E_X]
        sub     ax, [bp+4]
        cmp     ax, -16
        jle     .next
        cmp     ax, SCREEN_W
        jge     .next
        push    ax
        push    word [si + E_Y]
        xor     dx, dx
        mov     al, [si + E_TYPE]
        cmp     al, ET_MUSHROOM
        jne     .not_m
        mov     bx, spr_mushroom
        jmp     short .draw
.not_m: cmp     al, ET_GOOMBA
        jne     .koopa
        mov     bx, spr_goomba
        cmp     byte [si + E_STATE], EST_FLAT
        jne     .g_anim
        mov     bx, spr_goomba_flat
        jmp     short .draw
.g_anim:
        test    word [frame_cnt], 8     ; walking animation = mirror
        jz      .draw
        mov     dx, 1
        jmp     short .draw
.koopa: cmp     byte [si + E_STATE], EST_SHELL
        jb      .k_walk
        mov     bx, spr_shell
        jmp     short .draw
.k_walk:
        mov     bx, spr_koopa
        cmp     word [si + E_VX], 0
        jge     .draw
        mov     dx, 1
.draw:  push    bx
        push    dx
        call    DrawSprite
.next:  add     si, E_SIZE
        dec     cx
        jnz     .loop
        PROC_LEAVE 2

; DrawEffects(camera) - the coin that pops out of a "?" block
DrawEffects:
        PROC_ENTER
        cmp     word [pop_timer], 0
        je      .out
        mov     ax, [pop_x]
        sub     ax, [bp+4]
        push    ax
        push    word [pop_y]
        push    word spr_coin
        push    word 0
        call    DrawSprite
.out:   PROC_LEAVE 2

; DrawMario(camera) - pose, form, facing and blinking
DrawMario:
        PROC_ENTER
        cmp     word [mario_invuln], 0
        je      .show
        test    word [frame_cnt], 1     ; blink: only every second frame
        jnz     .out
.show:  mov     ax, [mario_x]
        sub     ax, [bp+4]
        push    ax
        push    word [mario_y]
        xor     bx, bx                  ; pose: 0 stand
        cmp     word [mario_ground], 0
        jne     .ground
        mov     bx, 6                   ; jump
        jmp     short .pose
.ground:
        cmp     word [mario_vx], 0
        je      .pose
        mov     bx, 2                   ; run frame 1
        test    word [mario_anim], 4
        jz      .pose
        mov     bx, 4                   ; run frame 2
.pose:  cmp     word [mario_form], 0
        jne     .super
        push    word [small_sprites + bx]
        xor     ax, ax
        jmp     short .flags
.super: push    word [super_sprites + bx]
        mov     ax, 2                   ; tall
.flags: cmp     word [mario_facing], 0
        jne     .go
        or      ax, 1                   ; mirrored when facing left
.go:    push    ax
        call    DrawSprite
.out:   PROC_LEAVE 2

; DrawHud - the top 16-pixel strip and the black bottom strip
DrawHud:
        PROC_ENTER
        RECT    0, 0, SCREEN_W, HUD_H, COL_BLACK
        RECT    0, 192, SCREEN_W, 8, COL_BLACK
        TEXT    8, 0, str_score, COL_YELLOW
        NUM     8, 8, [score_lo], [score_hi], 6, COL_WHITE
        TEXT    72, 0, str_coins, COL_YELLOW
        TEXT    72, 8, str_x, COL_WHITE
        NUM     80, 8, [coins], 0, 2, COL_WHITE
        TEXT    128, 0, str_world, COL_YELLOW
        TEXT    128, 8, str_world_val, COL_WHITE
        TEXT    184, 0, str_time, COL_YELLOW
        mov     bx, COL_WHITE
        cmp     word [time_left], 100   ; hurry: blink red below 100
        jge     .col
        test    word [frame_cnt], 8
        jz      .col
        mov     bx, COL_RED
.col:   NUM     184, 8, [time_left], 0, 3, bx
        TEXT    232, 0, str_lives, COL_YELLOW
        TEXT    232, 8, str_x, COL_WHITE
        NUM     240, 8, [lives], 0, 2, COL_WHITE
        SPRITE  278, 0, spr_heart_full, 0
        mov     ax, spr_heart_empty
        cmp     word [mario_hp], 2
        jb      .h2
        mov     ax, spr_heart_full
.h2:    push    word 296
        push    word 0
        push    ax
        push    word 0
        call    DrawSprite
        PROC_LEAVE 0

; RenderGame(camera) - frame step 9
RenderGame:
        PROC_ENTER
        call    ClearFrame
        push    word [bp+4]
        call    DrawMap
        push    word [bp+4]
        call    DrawEffects
        push    word [bp+4]
        call    DrawEntities
        push    word [bp+4]
        call    DrawMario
        call    DrawHud
        PROC_LEAVE 2

; =============================================================================
;  MODULES 14 / 15 - RESET, GAME STATES AND SCREENS
; =============================================================================
; ResetLevel - map, enemies, mushrooms, clock, camera and Mario
ResetLevel:
        PROC_ENTER
        push    es
        push    cs
        pop     es
        cld
        mov     si, level_original      ; original map -> working map
        mov     di, work_map
        mov     cx, MAP_W * MAP_H
        rep     movsb
        mov     si, enemy_init          ; enemy start table -> live table
        mov     di, enemies
        mov     cx, ENEMY_SLOTS * E_SIZE
        rep     movsb
        mov     cx, MUSH_SLOTS * E_SIZE ; mushroom slots empty
        xor     al, al
        rep     stosb
        pop     es
        mov     word [mario_xl], 0
        mov     word [mario_x], 32
        mov     word [mario_yl], 0
        mov     word [mario_y], 144
        mov     word [mario_vx], 0
        mov     word [mario_vy], 0
        mov     word [mario_h], 16
        mov     word [mario_hp], 1
        mov     word [mario_form], 0
        mov     word [mario_ground], 1
        mov     word [mario_facing], 1
        mov     word [mario_invuln], 0
        mov     word [mario_chain], 0
        mov     word [mario_anim], 0
        mov     word [mario_dead], 0
        mov     word [mario_prev_feet], 160
        mov     word [camera_x], 0
        mov     word [time_left], LEVEL_TIME
        mov     word [clock_acc], 0
        mov     word [pole_hit], 0
        mov     word [pop_timer], 0
        mov     word [death_timer], 0
        call    FlushKeys
        PROC_LEAVE 0

; NewGame - score, coins, lives and a fresh level
NewGame:
        PROC_ENTER
        mov     word [score_lo], 0
        mov     word [score_hi], 0
        mov     word [coins], 0
        mov     word [lives], START_LIVES
        call    ResetLevel
        PROC_LEAVE 0

; ---------------------------------------------------------------- TITLE
StateTitle:
        PROC_ENTER
        cmp     byte [key_state + KEY_F1], 0    ; F1 held: colour test (module 2)
        je      .normal
        call    ColourTest
        call    Present
        jmp     .out
.normal:
        push    word KEY_UP
        call    ConsumeKey
        or      ax, ax
        jz      .no_up
        mov     byte [title_sel], 0
.no_up: push    word KEY_DOWN
        call    ConsumeKey
        or      ax, ax
        jz      .no_down
        mov     byte [title_sel], 1
.no_down:
        push    word KEY_ESC
        call    ConsumeKey
        or      ax, ax
        jz      .no_esc
        mov     byte [state], ST_EXIT
        jmp     .out
.no_esc:
        push    word KEY_ENTER
        call    ConsumeKey
        or      ax, ax
        jz      .draw
        cmp     byte [title_sel], 0
        jne     .exit
        call    NewGame
        mov     byte [state], ST_PLAYING
        jmp     .out
.exit:  mov     byte [state], ST_EXIT
        jmp     .out
.draw:  RECT    0, 0, SCREEN_W, SCREEN_H, COL_SKY
        xor     si, si
.ground:
        mov     ax, si
        shl     ax, 4
        push    ax
        push    word 128
        push    word TILE_GROUND
        call    DrawTile
        mov     ax, si
        shl     ax, 4
        push    ax
        push    word 144
        push    word TILE_GROUND
        call    DrawTile
        inc     si
        cmp     si, 20
        jb      .ground
        RECT    0, 160, SCREEN_W, 40, COL_BLACK
        SPRITE  56, 112, spr_small_stand, 0
        SPRITE  248, 112, spr_goomba, 0
        SPRITE  200, 112, spr_koopa, 1
        TEXTBIG 30, 18, str_title1, COL_BLACK, 3
        TEXTBIG 28, 16, str_title1, COL_RED, 3
        TEXTBIG 90, 46, str_title2, COL_BLACK, 3
        TEXTBIG 88, 44, str_title2, COL_YELLOW, 3
        TEXT    120, 84, str_start, COL_BLACK
        TEXT    120, 100, str_exit, COL_BLACK
        mov     ax, 84
        cmp     byte [title_sel], 0
        je      .mark
        mov     ax, 100
.mark:  push    word 104
        push    ax
        push    word str_arrow
        push    word COL_RED
        push    word 1
        call    DrawString
        TEXT    56, 164, str_course, COL_WHITE
        TEXT    40, 176, str_team, COL_YELLOW
        call    Present
.out:   PROC_LEAVE 0

; -------------------------------------------------------------- PLAYING
StatePlaying:
        PROC_ENTER
        push    word KEY_P
        call    ConsumeKey
        or      ax, ax
        jz      .no_pause
        mov     byte [state], ST_PAUSED
        RECT    96, 80, 128, 40, COL_BLACK
        TEXTBIG 112, 92, str_paused, COL_WHITE, 2
        call    Present
        jmp     .out
.no_pause:
        push    word KEY_ESC
        call    ConsumeKey
        or      ax, ax
        jz      .no_esc
        mov     byte [state], ST_TITLE
        call    FlushKeys
        jmp     .out
.no_esc:
        call    DebugKeys
        call    UpdateMario             ; 3
        call    UpdateEnemies           ; 4
        call    ResolveEntities         ; 5
        call    ScanTiles
        ; 6. clock (from real timer ticks), invulnerability, coin pop
        mov     ax, [tick_delta]
        add     [clock_acc], ax
.clock: cmp     word [clock_acc], TICKS_PER_SEC
        jb      .inv
        sub     word [clock_acc], TICKS_PER_SEC
        cmp     word [time_left], 0
        je      .clock
        dec     word [time_left]
        jmp     short .clock
.inv:   cmp     word [mario_invuln], 0
        je      .pop
        dec     word [mario_invuln]
.pop:   cmp     word [pop_timer], 0
        je      .checks
        dec     word [pop_timer]
        sub     word [pop_y], 3
.checks:
        ; 7. death and flag pole
        cmp     word [mario_dead], 0
        jne     .hop
        cmp     word [time_left], 0
        je      .hop
        cmp     word [mario_y], 192     ; pit: top of Mario below the map
        jge     .pit
        cmp     word [pole_hit], 0
        jne     .win
        jmp     short .camera
.hop:   mov     word [mario_vy], DEATH_HOP
        jmp     short .die
.pit:   cmp     word [mario_vy], 0
        jge     .die
        mov     word [mario_vy], 0
.die:   mov     word [mario_vx], 0
        mov     word [mario_ground], 0
        mov     word [mario_invuln], 0
        mov     word [death_timer], 0
        mov     byte [state], ST_DYING
        jmp     short .camera
.win:   call    StartWin
.camera:
        call    UpdateCamera            ; 8
        push    word [camera_x]
        call    RenderGame              ; 9
        call    Present                 ; 10
.out:   PROC_LEAVE 0

; DebugKeys (listed in the README): F1 time=5s, F2 coins=99, F3 Super, F4 skip
DebugKeys:
        PROC_ENTER
        push    word KEY_F1
        call    ConsumeKey
        or      ax, ax
        jz      .f2
        mov     word [time_left], 5
        mov     word [clock_acc], 0
.f2:    push    word KEY_F2
        call    ConsumeKey
        or      ax, ax
        jz      .f3
        mov     word [coins], 99
.f3:    push    word KEY_F3
        call    ConsumeKey
        or      ax, ax
        jz      .f4
        cmp     word [mario_hp], 2
        jae     .f4
        mov     word [mario_hp], 2
        mov     word [mario_form], 1
        sub     word [mario_y], 16
        mov     word [mario_h], 32
.f4:    push    word KEY_F4
        call    ConsumeKey
        or      ax, ax
        jz      .out
        mov     word [mario_x], 784
        mov     word [camera_x], 624
.out:   PROC_LEAVE 0

; StartWin - flag pole touched: score by height, freeze clock, snap to pole
StartWin:
        PROC_ENTER
        mov     bx, [mario_y]
        add     bx, [mario_h]
        dec     bx
        shr     bx, 4                   ; map row of Mario's feet
        cmp     bx, 11
        jbe     .row_ok
        mov     bx, 11
.row_ok:
        shl     bx, 1
        push    word [flag_points + bx]
        call    AddScore
        mov     ax, [pole_col]
        shl     ax, 4
        sub     ax, 7
        mov     [mario_x], ax
        mov     word [mario_xl], 0
        mov     word [mario_vx], 0
        mov     word [mario_vy], 0
        mov     word [mario_ground], 0  ; hanging pose
        mov     word [mario_facing], 1
        mov     word [win_phase], 0
        mov     word [win_timer], 0
        mov     byte [state], ST_WINSEQ
        PROC_LEAVE 0

; ---------------------------------------------------------------- PAUSED
StatePaused:
        PROC_ENTER
        push    word KEY_P
        call    ConsumeKey
        or      ax, ax
        jz      .esc
        mov     byte [state], ST_PLAYING
        jmp     .out
.esc:   push    word KEY_ESC
        call    ConsumeKey
        or      ax, ax
        jz      .out
        mov     byte [state], ST_TITLE
        call    FlushKeys
.out:   PROC_LEAVE 0

; ---------------------------------------------------------------- DYING
StateDying:
        PROC_ENTER
        inc     word [death_timer]
        mov     ax, [mario_vy]
        add     ax, GRAVITY
        cmp     ax, MAX_FALL
        jle     .g
        mov     ax, MAX_FALL
.g:     mov     [mario_vy], ax
        push    word mario_yl
        push    ax
        call    AddFixed                ; no collisions while dying
        push    word [camera_x]
        call    RenderGame
        call    Present
        mov     ax, [death_timer]
        cmp     ax, 150
        jae     .finish
        cmp     ax, 45                  ; about 1.5 seconds
        jb      .out
        cmp     word [mario_y], 200
        jl      .out
.finish:
        dec     word [lives]
        mov     word [state_timer], LIFELOST_FRAMES
        mov     byte [state], ST_LIFELOST
        cmp     word [lives], 0
        jg      .out
        mov     byte [state], ST_GAMEOVER
        call    FlushKeys
.out:   PROC_LEAVE 0

; ------------------------------------------------------------- LIFE LOST
StateLifeLost:
        PROC_ENTER
        RECT    0, 0, SCREEN_W, SCREEN_H, COL_BLACK
        TEXT    124, 72, str_world_full, COL_WHITE
        SPRITE  124, 100, spr_small_stand, 0
        TEXT    148, 106, str_x, COL_WHITE
        NUM     164, 106, [lives], 0, 2, COL_WHITE
        call    Present
        dec     word [state_timer]
        jnz     .out
        call    ResetLevel
        mov     byte [state], ST_PLAYING
.out:   PROC_LEAVE 0

; -------------------------------------------------------------- WIN SEQUENCE
StateWinSeq:
        PROC_ENTER
        cmp     word [win_phase], 0
        jne     .walk
        mov     ax, [mario_y]           ; slide down the pole, 3 px per frame
        add     ax, 3
        mov     bx, ax
        add     bx, [mario_h]
        cmp     bx, 144                 ; top of the base block
        jl      .slide_ok
        mov     ax, 144
        sub     ax, [mario_h]
        mov     word [win_phase], 1
        mov     word [mario_ground], 1
        mov     word [mario_vx], WALK_MAX
        mov     word [win_timer], 0
.slide_ok:
        mov     [mario_y], ax
        jmp     short .draw
.walk:  inc     word [mario_x]          ; walk towards the castle for 1 second
        inc     word [mario_anim]
        inc     word [win_timer]
        cmp     word [win_timer], 30
        jb      .draw
        mov     ax, [time_left]         ; time bonus: seconds left x 50
        mov     dx, 50
        mul     dx
        mov     [bonus_points], ax
        push    ax
        call    AddScore
        mov     byte [state], ST_LEVELDONE
        call    FlushKeys
        jmp     .out
.draw:  push    word [camera_x]
        call    RenderGame
        call    Present
.out:   PROC_LEAVE 0

; ------------------------------------------------------- LEVEL COMPLETE
StateLevelDone:
        PROC_ENTER
        push    word KEY_ENTER
        call    ConsumeKey
        or      ax, ax
        jz      .draw
        mov     byte [state], ST_TITLE
        call    FlushKeys
        jmp     .out
.draw:  RECT    0, 0, SCREEN_W, SCREEN_H, COL_BLACK
        TEXTBIG 48, 28, str_complete, COL_YELLOW, 2
        TEXT    64, 72, str_score, COL_WHITE
        NUM     168, 72, [score_lo], [score_hi], 6, COL_WHITE
        TEXT    64, 88, str_coins, COL_WHITE
        NUM     168, 88, [coins], 0, 2, COL_WHITE
        TEXT    64, 104, str_timeleft, COL_WHITE
        mov     ax, [bonus_points]
        xor     dx, dx
        mov     bx, 50
        div     bx                      ; seconds left = bonus / 50
        NUM     168, 104, ax, 0, 3, COL_WHITE
        TEXT    200, 104, str_times50, COL_WHITE
        TEXT    64, 120, str_bonus, COL_WHITE
        NUM     168, 120, [bonus_points], 0, 5, COL_YELLOW
        TEXT    80, 160, str_enter, COL_WHITE
        call    Present
.out:   PROC_LEAVE 0

; -------------------------------------------------------------- GAME OVER
StateGameOver:
        PROC_ENTER
        push    word KEY_ENTER
        call    ConsumeKey
        or      ax, ax
        jz      .draw
        mov     byte [state], ST_TITLE
        call    FlushKeys
        jmp     .out
.draw:  RECT    0, 0, SCREEN_W, SCREEN_H, COL_BLACK
        TEXTBIG 72, 56, str_gameover, COL_RED, 2
        TEXT    80, 104, str_final, COL_WHITE
        NUM     184, 104, [score_lo], [score_hi], 6, COL_WHITE
        TEXT    80, 150, str_enter, COL_WHITE
        call    Present
.out:   PROC_LEAVE 0

; =============================================================================
;  DATA
; =============================================================================
state_table     dw      StateTitle, StatePlaying, StatePaused, StateDying
                dw      StateLifeLost, StateWinSeq, StateLevelDone
                dw      StateGameOver, 0

stomp_table     dw      100, 200, 400, 500, 800, 1000, 2000, 4000, 5000, 8000
flag_points     dw      5000, 5000, 5000, 5000, 2000, 800, 400, 400, 100, 100, 100, 100

small_sprites   dw      spr_small_stand, spr_small_run1, spr_small_run2, spr_small_jump
super_sprites   dw      spr_super_stand, spr_super_run, spr_super_run, spr_super_jump

; palette: 16 colours, 6-bit R,G,B
palette         db      0,0,0,      23,37,63,   54,10,0,    63,47,44
                db      34,5,0,     50,19,3,    0,0,0,      63,63,63
                db      62,46,0,    0,42,0,     0,22,0,     63,38,14
                db      0,16,50,    47,47,47,   29,29,29,   40,60,16

; ASCII art character -> palette index (pairs, zero terminated)
colour_pairs    db      's',1, 'R',2, 'k',3, 'B',4, 'O',5, 'K',6, 'W',7, 'Y',8
                db      'G',9, 'D',10, 'T',11, 'U',12, 'L',13, 'X',14, 'H',15, 0
; level map character -> tile code
tile_pairs      db      'G',1, 'B',2, 'Q',3, 'M',4, 'E',5, '<',6, '>',7, '(',8
                db      ')',9, 'S',10, 'C',11, '|',12, 'o',13, 'F',14, 0

str_title1      db      'SUPER MARIO', 0
str_title2      db      'ENGINE', 0
str_start       db      'START GAME', 0
str_exit        db      'EXIT', 0
str_arrow       db      '>', 0
str_course      db      'EL2003 COAL  FALL 2026', 0
str_team        db      'TEAM: STUDENT 1 + STUDENT 2', 0
str_score       db      'SCORE', 0
str_coins       db      'COINS', 0
str_world       db      'WORLD', 0
str_world_val   db      '1-1', 0
str_world_full  db      'WORLD 1-1', 0
str_time        db      'TIME', 0
str_lives       db      'LIVES', 0
str_x           db      'x', 0
str_paused      db      'PAUSED', 0
str_complete    db      'LEVEL COMPLETE', 0
str_timeleft    db      'TIME LEFT', 0
str_times50     db      'x 50', 0
str_bonus       db      'TIME BONUS', 0
str_enter       db      'PRESS ENTER', 0
str_gameover    db      'GAME OVER', 0
str_final       db      'FINAL SCORE', 0
str_coltest     db      'COLOUR TEST', 0
msg_no_memory   db      'Not enough memory.', 13, 10, '$'

; ---- system variables
fb_seg          dw      0
font_seg        dw      0
font_off        dw      0
old_kbd         dd      0
old_timer       dd      0
tick_counter    dw      0
tick_acc        dw      0
last_tick       dw      0
tick_delta      dw      1
kb_ext          db      0
frame_cnt       dw      0
glyph_buf       times 8 db 0
; ---- game variables
state           db      ST_TITLE
title_sel       db      0
score_lo        dw      0               ; 32-bit score: low word first
score_hi        dw      0
coins           dw      0
lives           dw      START_LIVES
time_left       dw      LEVEL_TIME
clock_acc       dw      0
camera_x        dw      0
state_timer     dw      0
death_timer     dw      0
win_phase       dw      0
win_timer       dw      0
bonus_points    dw      0
pole_hit        dw      0
pole_col        dw      0
pop_x           dw      0
pop_y           dw      0
pop_timer       dw      0
; ---- hero data
mario_xl        dw      0
mario_x         dw      32
mario_yl        dw      0
mario_y         dw      144
mario_vx        dw      0
mario_vy        dw      0
mario_h         dw      16
mario_hp        dw      1
mario_form      dw      0
mario_ground    dw      1
mario_facing    dw      1
mario_invuln    dw      0
mario_chain     dw      0
mario_anim      dw      0
mario_dead      dw      0
mario_prev_feet dw      160

enemy_init:     ENEMY   ET_GOOMBA, 15, 9
                ENEMY   ET_GOOMBA, 24, 9
                ENEMY   ET_GOOMBA, 26, 9
                ENEMY   ET_GOOMBA, 36, 9
                ENEMY   ET_KOOPA, 40, 9
                ENEMY   ET_GOOMBA, 43, 9
                ENEMY   ET_KOOPA, 48, 9
                ENEMY   ET_NONE, 0, 0

; ---- level: original (never changed) and working copy
level_original:
        db      "............................................................"          ; row  0
        db      "........................................................o..."          ; row  1
        db      "........................................................F..."          ; row  2
        db      "........................................................|..."          ; row  3
        db      "........................................................|..."          ; row  4
        db      ".........CC.............................................|..."          ; row  5
        db      "........Q..BMBQB......Q.BBBB........BBMBB............S..|..."          ; row  6
        db      ".............................CCC.<>..........CC.....SSCC|..."          ; row  7
        db      ".....CCC...........<>............()................SSS..|..."          ; row  8
        db      "...................()............()...............SSSS..S..."          ; row  9
        db      "GGGGGGGGGGGGGGGGGGGGGGGGGGGGG...GGGGGGGGGGGGG..GGGGGGGGGGGGG"          ; row 10
        db      "GGGGGGGGGGGGGGGGGGGGGGGGGGGGG...GGGGGGGGGGGGG..GGGGGGGGGGGGG"          ; row 11

; ---- art: 16x16 bitmaps written as text, translated at start-up
%macro ROW 1
%strlen _n %1
%if _n != 16
%error "art row is not 16 characters"
%endif
        db      %1
%endmacro

%macro SKYROW 0
        ROW     "ssssssssssssssss"
%endmacro
%macro BLANK 0
        ROW     "................"
%endmacro

art_start:
; ------------------------------------------------------------- tiles 0..14
tile_gfx:
; 0 sky
%rep 16
        SKYROW
%endrep
; 1 ground
        ROW     "KKKKKKKKKKKKKKKK"
%rep 6
        ROW     "BBBBBBBKBBBBBBBK"
%endrep
        ROW     "KKKKKKKKKKKKKKKK"
%rep 7
        ROW     "KBBBBBBBKBBBBBBB"
%endrep
        ROW     "KKKKKKKKKKKKKKKK"
; 2 brick
        ROW     "KKKKKKKKKKKKKKKK"
%rep 6
        ROW     "OOOOOOOKOOOOOOOK"
%endrep
        ROW     "KKKKKKKKKKKKKKKK"
%rep 7
        ROW     "KOOOOOOOKOOOOOOO"
%endrep
        ROW     "KKKKKKKKKKKKKKKK"
; 3 and 4: "?" block (coin / mushroom look the same)
%rep 2
        ROW     "KKKKKKKKKKKKKKKK"
        ROW     "KYYYYYYYYYYYYYYK"
        ROW     "KYYYYYBBBBYYYYYK"
        ROW     "KYYYYBBYYBBYYYYK"
        ROW     "KYYYYBBYYBBYYYYK"
        ROW     "KYYYYYYYBBYYYYYK"
        ROW     "KYYYYYYBBYYYYYYK"
        ROW     "KYYYYYYBBYYYYYYK"
        ROW     "KYYYYYYBBYYYYYYK"
        ROW     "KYYYYYYYYYYYYYYK"
        ROW     "KYYYYYYBBYYYYYYK"
        ROW     "KYYYYYYBBYYYYYYK"
        ROW     "KYYYYYYYYYYYYYYK"
        ROW     "KYYYYYYYYYYYYYYK"
        ROW     "KYYYYYYYYYYYYYYK"
        ROW     "KKKKKKKKKKKKKKKK"
%endrep
; 5 empty block
        ROW     "KKKKKKKKKKKKKKKK"
%rep 14
        ROW     "KBBBBBBBBBBBBBBK"
%endrep
        ROW     "KKKKKKKKKKKKKKKK"
; 6 pipe top-left
        ROW     "KKKKKKKKKKKKKKKK"
%rep 14
        ROW     "KGHHGGGGGGGGGGGG"
%endrep
        ROW     "KKKKKKKKKKKKKKKK"
; 7 pipe top-right
        ROW     "KKKKKKKKKKKKKKKK"
%rep 14
        ROW     "GGGGGGGGGGGGDDGK"
%endrep
        ROW     "KKKKKKKKKKKKKKKK"
; 8 pipe body-left
%rep 16
        ROW     "sKGHHGGGGGGGGGGG"
%endrep
; 9 pipe body-right
%rep 16
        ROW     "GGGGGGGGGGGDDGKs"
%endrep
; 10 stair block
        ROW     "KKKKKKKKKKKKKKKK"
        ROW     "KTTTTTTTTTTTTTBK"
%rep 12
        ROW     "KTOOOOOOOOOOOOBK"
%endrep
        ROW     "KBBBBBBBBBBBBBBK"
        ROW     "KKKKKKKKKKKKKKKK"
; 11 coin
        SKYROW
        SKYROW
        ROW     "ssssssYYYYssssss"
        ROW     "sssssYYWYYYsssss"
        ROW     "sssssYYWYYYsssss"
        ROW     "sssssYYWYYBsssss"
        ROW     "sssssYYWYYBsssss"
        ROW     "sssssYYWYYBsssss"
        ROW     "sssssYYWYYBsssss"
        ROW     "sssssYYWYYBsssss"
        ROW     "sssssYYWYYBsssss"
        ROW     "sssssYYYYBBsssss"
        ROW     "ssssssYYBBssssss"
        SKYROW
        SKYROW
        SKYROW
; 12 flag pole
%rep 16
        ROW     "sssssssGDsssssss"
%endrep
; 13 pole top ball
%rep 5
        SKYROW
%endrep
        ROW     "ssssssGGGGssssss"
        ROW     "sssssGHHGGDsssss"
        ROW     "sssssGHGGGDsssss"
        ROW     "sssssGGGGGDsssss"
        ROW     "ssssssGDDDssssss"
        ROW     "sssssssGDsssssss"
%rep 5
        ROW     "sssssssGDsssssss"
%endrep
; 14 pole with flag cloth
        ROW     "sssssssGDsssssss"
        ROW     "sssssssGDsssssss"
        ROW     "WWWWWWWGDsssssss"
        ROW     "sWWWWWWGDsssssss"
        ROW     "ssWWWWWGDsssssss"
        ROW     "sssWWWWGDsssssss"
        ROW     "ssssWWWGDsssssss"
        ROW     "sssssWWGDsssssss"
%rep 8
        ROW     "sssssssGDsssssss"
%endrep

; ---------------------------------------------------------- Small Mario
spr_small_stand:
        ROW     "....RRRRR......."
        ROW     "...RRRRRRRRR...."
        ROW     "...BBBkkkKk....."
        ROW     "..BkBkkkkKkkk..."
        ROW     "..BkBBkkkkKkkk.."
        ROW     "..BBkkkkKKKK...."
        ROW     "....kkkkkkk....."
        ROW     "...RRURRRR......"
        ROW     "..RRRURRURRR...."
        ROW     ".RRRRUUUURRRR..."
        ROW     ".kkRUYUUYURkk..."
        ROW     ".kkkUUUUUUkkk..."
        ROW     ".kkUUUUUUUUkk..."
        ROW     "...UUU..UUU....."
        ROW     "..BBB....BBB...."
        ROW     ".BBBB....BBBB..."
spr_small_run1:
        ROW     "....RRRRR......."
        ROW     "...RRRRRRRRR...."
        ROW     "...BBBkkkKk....."
        ROW     "..BkBkkkkKkkk..."
        ROW     "..BkBBkkkkKkkk.."
        ROW     "..BBkkkkKKKK...."
        ROW     "....kkkkkkk....."
        ROW     "...RRURRRR......"
        ROW     "..RRRURRURRR...."
        ROW     ".RRRRUUUURRRR..."
        ROW     ".kkRUYUUYURkk..."
        ROW     "..kUUUUUUUUkk..."
        ROW     "..kUUUUUUUU.k..."
        ROW     ".BBBUUU..UUU...."
        ROW     ".BBB.....UUBB..."
        ROW     "..B........BBB.."
spr_small_run2:
        ROW     "....RRRRR......."
        ROW     "...RRRRRRRRR...."
        ROW     "...BBBkkkKk....."
        ROW     "..BkBkkkkKkkk..."
        ROW     "..BkBBkkkkKkkk.."
        ROW     "..BBkkkkKKKK...."
        ROW     "....kkkkkkk....."
        ROW     "...RRURRRR......"
        ROW     "..RRRURRURRR...."
        ROW     ".RRRRUUUURRRR..."
        ROW     "..kRUYUUYURkk..."
        ROW     "...kUUUUUUUk...."
        ROW     "....UUUUUUU....."
        ROW     "....UUU.UUUBB..."
        ROW     "...BBB....BBB..."
        ROW     "...BBB....BBB..."
spr_small_jump:
        ROW     "....RRRRR...kk.."
        ROW     "...RRRRRRRRRkk.."
        ROW     "...BBBkkkKkkk..."
        ROW     "..BkBkkkkKkkk..."
        ROW     "..BkBBkkkkKkkk.."
        ROW     "..BBkkkkKKKK...."
        ROW     "....kkkkkkk.R..."
        ROW     "..RRRURRRURRR..."
        ROW     ".RRRRRURRURRRR.."
        ROW     ".RRRRUUUUURRRR.."
        ROW     "kkRRUYUUUYURR..."
        ROW     "kkkUUUUUUUUU...."
        ROW     "..kUUUUUUUUUBB.."
        ROW     "...UUUU..UUBBB.."
        ROW     "..BBB.....BBBB.."
        ROW     ".BBBB..........."
; ----------------------------------------------------------- Super Mario
%macro SUPER_TOP 0
        ROW     "....RRRRR......."
        ROW     "...RRRRRRRRR...."
        ROW     "...BBBkkkKk....."
        ROW     "..BkBkkkkKkkk..."
        ROW     "..BkBBkkkkKkkk.."
        ROW     "..BBkkkkKKKK...."
        ROW     "....kkkkkkk....."
        ROW     "...RRRURRRR....."
        ROW     "..RRRRURRURRRR.."
        ROW     ".RRRRRUUUURRRRR."
        ROW     ".kkRRUYUUYURRkk."
        ROW     ".kkkRUUUUUURkkk."
        ROW     ".kkkUUUUUUUUkkk."
        ROW     "..kkUUUUUUUUkk.."
        ROW     "...UUUUUUUUUU..."
        ROW     "..UUUUUUUUUUUU.."
%endmacro
spr_super_stand:
        SUPER_TOP
        ROW     "..UUUUUUUUUUUU.."
        ROW     "..UUUUUUUUUUUU.."
        ROW     "..UUUUUUUUUUUU.."
%rep 8
        ROW     "..UUUUU..UUUUU.."
%endrep
        ROW     "..UUUUU..UUUUU.."
        ROW     "..BBBBB..BBBBB.."
        ROW     ".BBBBBB..BBBBBB."
        ROW     ".BBBBBB..BBBBBB."
spr_super_run:
        SUPER_TOP
        ROW     "..UUUUUUUUUUUU.."
        ROW     "..UUUUUUUUUUUU.."
        ROW     "..UUUUUUUUUUUU.."
        ROW     ".UUUUU...UUUUU.."
        ROW     ".UUUUU....UUUU.."
        ROW     "UUUUU.....UUUU.."
        ROW     "UUUU......UUUU.."
        ROW     "UUUU.......UUU.."
        ROW     "BBBB.......UUU.."
        ROW     "BBBBB......UUU.."
        ROW     "BBBBB......BBBB."
        ROW     ".BBB.......BBBB."
        ROW     "...............B"
        ROW     "................"
        ROW     "................"
        ROW     "................"
spr_super_jump:
        SUPER_TOP
        ROW     "..UUUUUUUUUUUU.."
        ROW     "..UUUUUUUUUUUU.."
        ROW     "..UUUUUUUUUUUU.."
        ROW     "..UUUUU..UUUUUU."
        ROW     "..UUUUU...UUUUU."
        ROW     "..UUUU.....UUUU."
        ROW     "..UUUU.....UUUU."
        ROW     ".BBBBB.....UUUU."
        ROW     ".BBBBB.....BBBBB"
        ROW     ".BBBB......BBBBB"
        ROW     "................"
        ROW     "................"
        ROW     "................"
        ROW     "................"
        ROW     "................"
        ROW     "................"

; ------------------------------------------------------------- enemies etc.
spr_goomba:
        BLANK
        ROW     ".....BBBBBB....."
        ROW     "...BBBBBBBBBB..."
        ROW     "..BBBBBBBBBBBB.."
        ROW     ".BBBBBBBBBBBBBB."
        ROW     ".BBKKBBBBBBKKBB."
        ROW     "BBBKWWBBBBWWKBBB"
        ROW     "BBBBKWKBBKWKBBBB"
        ROW     "BBBBBBBBBBBBBBBB"
        ROW     "..BBBBTTTTBBBB.."
        ROW     "....TTTTTTTT...."
        ROW     "....TTWWWWTT...."
        ROW     "....TTTTTTTT...."
        ROW     "...KKK....KKK..."
        ROW     "..KKKKK..KKKKK.."
        ROW     "..KKKKK..KKKKK.."
spr_goomba_flat:
%rep 11
        BLANK
%endrep
        ROW     "...BBBBBBBBBB..."
        ROW     ".BBBKWBBBBWKBBB."
        ROW     "BBBBBBBBBBBBBBBB"
        ROW     ".TTTTTTTTTTTTTT."
        ROW     "..KKKK....KKKK.."
spr_koopa:
        ROW     "......kkkk......"
        ROW     ".....kkkkkk....."
        ROW     ".....kKWkkkk...."
        ROW     ".....kkkkkk....."
        ROW     "......kkkk......"
        ROW     "....GGGGGGGG...."
        ROW     "...GGDGGGGDGG..."
        ROW     "..GGGDGGGGDGGG.."
        ROW     "..GGDDGGGGDDGG.."
        ROW     "..GGGGGGGGGGGG.."
        ROW     "..GGGDGGGGDGGG.."
        ROW     "..TTGGGGGGGGTT.."
        ROW     "...TTTTTTTTTT..."
        ROW     "...kk......kk..."
        ROW     "..kkkk....kkkk.."
        ROW     "..BBBB....BBBB.."
spr_shell:
        BLANK
        BLANK
        BLANK
        BLANK
        ROW     ".....GGGGGG....."
        ROW     "...GGGGGGGGGG..."
        ROW     "..GGDGGGGGGDGG.."
        ROW     ".GGGDGGWWGGDGGG."
        ROW     ".GGDDGWWWWGDDGG."
        ROW     ".GGGGGGWWGGGGGG."
        ROW     ".GGDGGGGGGGGDGG."
        ROW     ".TGGDDGGGGDDGGT."
        ROW     ".TTTGGGGGGGGTTT."
        ROW     "..TTTTTTTTTTTT.."
        ROW     "...TTTTTTTTTT..."
        BLANK
spr_mushroom:
        BLANK
        ROW     ".....RRRRRR....."
        ROW     "...RRRWWWWRRR..."
        ROW     "..RRWWWWWWRRRR.."
        ROW     ".RRRWWWWWWRRWWR."
        ROW     ".RRRRWWWWRRRWWR."
        ROW     "RRWWRRRRRRRWWRRR"
        ROW     "RWWWWRRRRRRWWWRR"
        ROW     "RWWWWRRRRRRRRRRR"
        ROW     "RRWWRRRRRRRRWWRR"
        ROW     "..KKTTTTTTTTKK.."
        ROW     "....TTKTTKTT...."
        ROW     "....TTTTTTTT...."
        ROW     "....TTTTTTTT...."
        ROW     ".....TTTTTT....."
        BLANK
spr_coin:
        BLANK
        BLANK
        ROW     "......YYYY......"
        ROW     ".....YYWYYY....."
        ROW     ".....YYWYYB....."
        ROW     ".....YYWYYB....."
        ROW     ".....YYWYYB....."
        ROW     ".....YYWYYB....."
        ROW     ".....YYWYYB....."
        ROW     ".....YYWYYB....."
        ROW     ".....YYYYBB....."
        ROW     "......YYBB......"
        BLANK
        BLANK
        BLANK
        BLANK
spr_heart_full:
        BLANK
        BLANK
        ROW     "..RRRR....RRRR.."
        ROW     ".RRWRRR..RRRRR.."
        ROW     ".RWRRRRRRRRRRR.."
        ROW     ".RRRRRRRRRRRRR.."
        ROW     ".RRRRRRRRRRRRR.."
        ROW     "..RRRRRRRRRRR..."
        ROW     "...RRRRRRRRR...."
        ROW     "....RRRRRRR....."
        ROW     ".....RRRRR......"
        ROW     "......RRR......."
        ROW     ".......R........"
        BLANK
        BLANK
        BLANK
spr_heart_empty:
        BLANK
        BLANK
        ROW     "..XXXX....XXXX.."
        ROW     ".X....X..X....X."
        ROW     ".X.....XX.....X."
        ROW     ".X............X."
        ROW     ".X............X."
        ROW     "..X..........X.."
        ROW     "...X........X..."
        ROW     "....X......X...."
        ROW     ".....X....X....."
        ROW     "......X..X......"
        ROW     ".......XX......."
        BLANK
        BLANK
        BLANK
art_end:

; ---- big tables (zero filled)
key_state       times 128 db 0
key_hit         times 128 db 0
xlat_tab        times 256 db 0
work_map        times MAP_W * MAP_H db 0
enemies         times ENT_COUNT * E_SIZE db 0
