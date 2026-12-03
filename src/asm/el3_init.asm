; el3_init.asm -- EtherLink III operational bring-up (COLD; %included by start.asm).
;
; After the probe activates the card at g_nic_io, program it to the operational state:
; station MAC -> Window 2, 10BaseT media enable -> Window 4, RX filter + RX/TX enable ->
; Window 1. Lifted from the extracted 3C509B Phase-4 I/O sequence
; (~/Development/3com-packet-driver/.../initialization_sequences.md) and cross-checked
; against the Nestor 8086 driver (set_address_4 / operational enable).
;
; Mostly shared EL3 core behaviour; the media step is the transceiver-specific part (floor
; assumes 10BaseT -- BNC/AUI selection from the EEPROM XCVR bits is a later refinement).
;
; The interrupt MASK is deliberately left disabled here: the ISR is not wired until the
; install milestone, and enabling RX_COMPLETE now would assert an unhandled IRQ. Leaves the
; card in Window 1, which is what the emitted PIO datapath assumes.

el3_init:
        mov     bx, [g_nic_io]              ; BX = I/O base (kept)
        mov     dx, bx
        add     dx, EL3_CMD                 ; DX = command/status register

        ; --- 3C509 (g_nic_gen 0): set ENA (Window 0 Configuration Control bit 0). In ISA mode (ID-port
        ;     or PnP activation) the driver must set it, else the adapter never drives its IRQ line
        ;     (3Com 09-0398-002B p. 7-4 step 8, p. 7-15). Before install enables any interrupt source.
        ;     3C515: unchanged (no write). ---
        cmp     byte [g_nic_gen], 0
        jne     .no_ena
        mov     ax, EL3_CMD_SELECT_WINDOW | EL3_W0_SETUP
        out     dx, ax
        push    dx
        mov     dx, bx
        add     dx, EL3_W0_CONFIG_CTRL
        mov     ax, EL3_CFG_ENA
        out     dx, ax
        pop     dx
        ; Leave Window 0 before the resets below: only Select Window is valid there (p. 7-22), and the
        ; ID-port activation / el3_load_mac_io / media_select all leave a 3C509 in Window 0. (3C515:
        ; unchanged.)
        mov     ax, EL3_CMD_SELECT_WINDOW | EL3_W1_OPERATING
        out     dx, ax
.no_ena:

        ; --- reset the TX and RX engines, waiting out CmdInProgress after each (Linux corkscrew_open /
        ;     el3_up). A 3C515 found by the legacy scan or ISA PnP never had the ID-port global reset. ---
        mov     ax, EL3_CMD_TX_RESET
        out     dx, ax
        call    isr_wait_cmd
        mov     ax, EL3_CMD_RX_RESET
        out     dx, ax
        call    isr_wait_cmd

        ; --- station address: Window 2, write the 6 MAC bytes (offsets 0..5) ---
        mov     ax, EL3_CMD_SELECT_WINDOW | EL3_W2_STATION_ADDR
        out     dx, ax
        push    dx
        mov     dx, bx                      ; DX = io_base + station reg 0
        mov     si, g_mac
        mov     cx, 6
.macw:
        lodsb
        out     dx, al
        inc     dx
        loop    .macw
        pop     dx                          ; DX = command register again

        ; --- transceiver (media_select chose g_media): make the card use it ---
        mov     byte [g_lbd], 0
        cmp     byte [g_nic_gen], 0
        je      .xcvr509
        ; 3C515: InternalConfig xcvrSelect (Window 3, bits 20-22 = high word bits 4-6)
        mov     ax, EL3_CMD_SELECT_WINDOW | EL3_W3_CONFIG
        out     dx, ax
        push    dx
        mov     dx, bx
        add     dx, EL3_CS_W3_INTCFG_HI
        in      ax, dx
        and     ax, ~(EL3_CS_XCVR_MASK << EL3_CS_XCVR_SHIFT) & 0xFFFF
        mov     cl, [g_media]
        xor     ch, ch
        shl     cx, 1
        shl     cx, 1
        shl     cx, 1
        shl     cx, 1
        or      ax, cx
        out     dx, ax
        pop     dx
        jmp     .media
.xcvr509:
        ; 3C509: only an explicit /m= rewrites the address configuration's transceiver bits (the EEPROM value
        ; is already there)
        cmp     byte [g_media_src], 2
        jne     .lbd509
        mov     ax, EL3_CMD_SELECT_WINDOW | EL3_W0_SETUP
        out     dx, ax
        push    dx
        mov     dx, bx
        add     dx, EL3_W0_ADDR_CFG
        in      ax, dx
        and     ax, 0x3FFF
        mov     ch, [g_media]               ; 0 TP, 1 AUI, 3 BNC -> bits 14-15
        mov     cl, 6
        shl     ch, cl
        xor     cl, cl
        or      ax, cx
        out     dx, ax
        pop     dx
        jmp     .media
.lbd509:
        ; 3C509 TP chosen by the EEPROM (or the RJ45 default): the EEPROM Software Information word's LBD
        ; bit says whether to set link beat (Window 4 bit 7): 0 -> set, 1 -> leave clear (p. 7-26). An
        ; explicit /m=tp wins and keeps link beat on. Then re-read word 3 so the Product ID stays in the
        ; EEPROM Data register (p. 7-22).
        cmp     byte [g_media], MEDIA_TP
        jne     .media
        mov     ax, EL3_CMD_SELECT_WINDOW | EL3_W0_SETUP
        out     dx, ax
        push    dx
        push    bp
        mov     bp, EL3_W0_EE_CMD
        mov     ax, EL3_EE_SW_INFO
        call    el3_ee_word
        and     ah, EL3_EE_SWINFO_LBD >> 8
        mov     [g_lbd], ah
        mov     ax, EL3_EE_PROD_ID
        call    el3_ee_word
        pop     bp
        pop     dx
.media:
        ; --- media: Window 4 -- 10BASE-T link beat + jabber guard, AUI SQE, 100BASE-TX/FX link detect,
        ;     BNC/MII nothing (Linux media_tbl), keeping the other bits ---
        mov     ax, EL3_CMD_SELECT_WINDOW | EL3_W4_MEDIA
        out     dx, ax
        push    dx
        mov     dx, bx
        add     dx, EL3_W4_MEDIA_STATUS
        in      ax, dx
        and     ax, ~(EL3_MEDIA_LBEAT_ENABLE | EL3_MEDIA_JABBER_ENABLE | EL3_MEDIA_SQE_ENABLE) & 0xFFFF
        mov     cl, [g_media]
        cmp     cl, MEDIA_TP
        jne     .m_aui
        or      ax, EL3_MEDIA_JABBER_ENABLE
        cmp     byte [g_lbd], 0             ; 3C509 EEPROM LBD (above): link beat stays off
        jne     .m_set
        or      ax, EL3_MEDIA_LBEAT_ENABLE
        jmp     .m_set
.m_aui:
        cmp     cl, MEDIA_AUI
        jne     .m_100
        or      ax, EL3_MEDIA_SQE_ENABLE
        jmp     .m_set
.m_100:
        cmp     cl, MEDIA_TX
        jb      .m_set                      ; BNC: none
        cmp     cl, MEDIA_MII
        jae     .m_set                      ; MII: none
        or      ax, EL3_MEDIA_LBEAT_ENABLE  ; 100BASE-TX/FX: link detect (Media_Lnk)
.m_set:
        out     dx, ax
        pop     dx
        cmp     byte [g_media], MEDIA_BNC
        jne     .no_coax
        mov     ax, EL3_CMD_START_COAX      ; BNC: start the internal transceiver, give it ~1 ms
        out     dx, ax
        call    io_delay
.no_coax:

        ; --- large frames: set allowLargePackets in MacControl (Window 3, off 6, bit 6) so the MAC
        ;     accepts FDDI-sized (<=4490 B excl FCS) RX instead of flagging oversize at 1518.
        ;     3C515 only (gated in build_plan); MacControl is cleared on reset, so write just the bit.
        cmp     byte [g_use_large], 0
        je      .no_large
        mov     ax, EL3_CMD_SELECT_WINDOW | 3        ; Window 3 (MAC control)
        out     dx, ax
        push    dx
        mov     dx, bx
        add     dx, EL3_CS_W3_MAC_CTRL               ; io_base + 0x06 = MacControl
        mov     ax, EL3_MAC_CTRL_ALLOW_LARGE         ; bit 6 = allowLargePackets
        out     dx, ax
        pop     dx
.no_large:

        ; --- operating: Window 1 (where the PIO datapath runs) ---
        mov     ax, EL3_CMD_SELECT_WINDOW | EL3_W1_OPERATING
        out     dx, ax

        ; accept frames addressed to our station + broadcast
        mov     ax, EL3_CMD_SET_RX_FILTER | EL3_RXF_STATION | EL3_RXF_BROADCAST
        out     dx, ax

        ; clear any latched interrupts: g_ack_cmd + TxComplete = 68FFh on the 3C509 (bits 10:8 must be 0,
        ; p. 6-7), 6FFFh on the 3C515 (build_plan)
        mov     ax, [g_ack_cmd]
        or      al, EL3_ST_TX_COMPLETE
        out     dx, ax

        ; hardware statistics on (Window 6 counters: frames TX/RX OK, collisions -- 3cdiag reads them)
        mov     ax, EL3_CMD_STATS_ENABLE
        out     dx, ax

        ; enable receiver and transmitter
        mov     ax, EL3_CMD_RX_ENABLE
        out     dx, ax
        mov     ax, EL3_CMD_TX_ENABLE
        out     dx, ax

        ; TX start threshold (precomputed per generation in build_plan): 3C509/B early-start
        ; for overlap/latency; 3C515 store-and-forward (the wire can out-drain PIO fill).
        mov     ax, [g_tx_start]
        out     dx, ax

        ; NOTE: SET_INTR_ENB is deferred to install (no ISR wired yet).
        ret

;------------------------------------------------------------------------------
; el3_load_mac_io -- read the station MAC (EEPROM words 0..2, big-endian) into g_mac through
; the Window 0 EEPROM interface of a card already activated at g_nic_io. The 3C509 ID-port
; path reads the MAC during contention; the PnP path has no ID port, so it reads here after
; activation, before el3_init writes it back to Window 2.
;
; Generation-aware: the 3C515 (Corkscrew) relocated the EEPROM registers to the +0x2000 ISA
; alias (cmd io+0x200A, data +2), vs the 3C509's io+0x0A/0x0C (Linux 3c515 + iPXE). Both put the
; EepromBusy bit in command-register bit 15, so we POLL it after each read command -- a fixed
; io_delay under-waits at a fast -icount shift (the read latency is virtual-time-gated), leaving
; the driver to read the 0x8000 busy placeholder as the MAC (seen as MYMAC=800080008000 on the
; Pentium cell). Cold. Clobbers AX, BX, CX, DX, SI, DI, BP.
;------------------------------------------------------------------------------
el3_load_mac_io:
        mov     bx, [g_nic_io]
        mov     dx, bx
        add     dx, EL3_CMD
        mov     ax, EL3_CMD_SELECT_WINDOW | EL3_W0_SETUP
        out     dx, ax
        mov     bp, EL3_W0_EE_CMD          ; 3C509: EEPROM cmd at io+0x0A
        cmp     byte [g_nic_gen], 0
        je      .eeoff
        mov     bp, EL3_CS_W0_EE_CMD       ; 3C515: io+0x200A (the +0x2000 ISA alias)
.eeoff:
        xor     di, di                     ; EEPROM word index 0..2
        xor     si, si                     ; byte offset into g_mac
.macw:
        mov     ax, di
        call    el3_ee_word
        mov     [g_mac + si], ah
        mov     [g_mac + si + 1], al
        add     si, 2
        inc     di
        cmp     di, 3
        jb      .macw
        ; 3C509 (ISA): leave the Product ID (word 3) in the EEPROM Data register after using the EEPROM,
        ; so EISA configuration software can still identify the card after a warm boot (3Com 09-0398-002B
        ; p. 7-22). 3C515: unchanged.
        cmp     byte [g_nic_gen], 0
        jne     .done
        mov     ax, EL3_EE_PROD_ID
        call    el3_ee_word
.done:
        ret

;------------------------------------------------------------------------------
; el3_ee_word -- read one EEPROM word through the Window 0 EEPROM registers (card in Window 0).
; in: AX = word address, BX = I/O base, BP = EEPROM command offset (EL3_W0_EE_CMD / EL3_CS_W0_EE_CMD).
; out: AX = the word. Clobbers DX.
;------------------------------------------------------------------------------
el3_ee_word:
        mov     dx, bx
        add     dx, bp                     ; EEPROM command register
        or      ax, EL3_EE_READ            ; 0x80 | word addr -> issue read
        out     dx, ax
        ; Poll EepromBusy (command-register bit 15) until the read completes. Each IN advances the
        ; emulator's virtual-time read gate, so this waits the true ~162 us latency at ANY -icount shift
        ; (a fixed delay loop under-waits at a fast shift -> reads the 0x8000 busy value). Bounded so a
        ; card/model that never asserts busy just falls through; io_delay then covers the latency.
        push    cx
        push    si
        mov     si, EL3_EE_BUSY            ; 3C509: busy = bit 15
        cmp     byte [g_nic_gen], 0
        je      .eebit
        mov     si, EL3_CS_EE_BUSY         ; 3C515: busy = bit 9 (Linux 3c515)
.eebit:
        xor     cx, cx                     ; up to 65536 polls; exits early the moment busy clears
.eebusy:
        in      ax, dx                     ; command register: EepromBusy
        test    ax, si
        jz      .eeready
        loop    .eebusy
.eeready:
        pop     si
        pop     cx
        call    io_delay                   ; latency margin (busy-bit-less HW; harmless over-wait)
        mov     dx, bx
        add     dx, bp
        add     dx, 2                      ; data register = command + 2
        in      ax, dx                     ; AX = word (MAC words: AH = first byte, big-endian)
        ret
