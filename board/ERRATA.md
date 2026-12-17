# Carrier Board Errata (`7628-legend-r2`)

Hardware findings, bench measurements, rework instructions for built boards, and design changes to fold into the next PCB revision of `board/power.kicad_sch` and `board/qmtech.kicad_pcb`.

---

## 1. Audible Whine from `SY8205FCC` COT Burst Oscillation & Unbuffered `PD_15V` Rail

**Affected circuits:** `U15` (`+3.39 V` 486 rail), `U14` (`+5 V` FPGA/Pico rail), `U16` (`FAN_12V` rail), and `PD_15V` input bus (`board/power.kicad_sch`, `board/jlcpcb/Carrier-BOM.csv`).

### Symptom
- Distinct, activity-dependent audible whine whenever the board is active (pitch changes between FPGA/flash programming, busy 486 workloads, etc.).
- Nearly silent only when the 486 is idle in FreeDOS with `HLT` power saving active.
- All DC rail voltages measure nominal on a multimeter.

### Bench Measurements (Rigol DS1054Z)
- **`LX3` (`U15`, `+3.39 V`):** Switching in **~110 µs bursts** followed by **~130 µs completely off**, repeating at **~4.2 kHz** (primary audible noise source).
- **`LX5` (`U14`, `+5 V`):** Switching in **~30 µs bursts** (pulsing at ~755 kHz / ~50% duty inside each burst) followed by **~35 µs off**, repeating at **~15–16 kHz**.
- **`PD_15V` (`C32`):** **~790 mVpp** downward dips (`15.2 V` down to `~14.4 V`) synced directly to `U15`'s 4.2 kHz bursts and `U14`'s ~15 kHz bursts.

### Root Cause
1. **Missing feedback feedforward (`C_ff`) / starved in-phase `FB` ripple on COT bucks:**
   - `U14`, `U15`, and `U16` are Silergy `SY8205FCC` 5 A, 500 kHz Constant-On-Time ("Instant PWM") synchronous bucks with automatic light-load PFM (no FCCM mode pin). At `15 V` input and `L = 4.7 µH`, the CCM/DCM boundary current ($I_{\text{crit}} = \Delta I_L / 2$) is high (`710 mA` on `+5 V`, `560 mA` on `+3.39 V`, `510 mA` on `12 V`).
   - None of the feedback dividers (`R69 = 220 kΩ / R70 = 30 kΩ`, `R71 = 69.8 kΩ / R72 = 15 kΩ`, `R79 = 510 kΩ / R80 = 27 kΩ`) have a feedforward capacitor (`C_ff`) across the upper resistor.
   - `U15` (`+3.39 V`) drives ~730 µF of ultra-low-ESR capacitance (`C45–C47` 3× 22 µF MLCC + `C66, C67` 2× 330 µF / 9 mΩ POSCAP `6TPF330M9L`), placing $f_{LC} \approx 2.7\text{ kHz}$ and attenuating the 500 kHz in-phase ESR ripple to ~0.3 mV at `FB3`. Without adequate in-phase ripple at `FB`, the COT loop overshoots into audio-band burst oscillation (4.2 kHz on `U15`, ~15 kHz on `U14`).
2. **Zero bulk electrolytic/polymer damping on `PD_15V` and `+5 V`:**
   - `PD_15V` has only six large Class-II ceramics (`C32, C33, C40, C41` 1210 10 µF/50 V X7R + `C70, C71` 1206 10 µF/50 V X5R; ~35–45 µF effective at 15 V DC bias). Behind a USB-C cable and PD charger, multi-amp switching bursts create large audio-band voltage dips across these 15 V-biased 1210/1206 MLCCs, causing strong piezoelectric singing through the 4-layer PCB.
   - `+5 V` similarly has only three 1210 ceramics (`C37–C39`) directly at `U14`'s output (`C18, C20` sit downstream of the `U7`/`U8` USB host power switches).

### Rework / Bodge for Existing `7628-legend-r2` Boards

![100 nF (104) feedforward capacitor rework on U15 and U14](../docs/images/errata-cff-rework.jpg)

- **Primary fix (verified on hardware):** Solder a **`100 nF` (`104`)** ceramic capacitor with short leads in parallel with `R71` — between **`U15` pin 5 (`FB3`, bottom-right corner leg)** and **`C47` top pad (`+3.3 V`)**. This passes 100% of `+3.3 V`'s in-phase ESR ripple into `FB3` (`100 nF × 15 kΩ = 1.5 ms < 6 ms` soft-start) and made the board quiet during operation.
- **Optional additional rework (if residual whine remains on another unit):**
  - **`U14` (`+5 V`) `C_ff`:** Solder `22–100 pF` (or `100 nF`, verified on `LX5` with a scope) between **`U14` pin 5 (`FB5`)** and **`C39` top pad (`+5 V`)**.
  - **`+5 V` bulk cap (pure through-hole):** Solder a `100–470 µF / 10–16 V` radial electrolytic on the **bottom side** across **`U4` pins `U863` (`+5 V`, `+`, silkscreen `63`) and `U861` (`GND`, `−`, silkscreen `61`)** (2.54 mm pitch).
  - **`PD_15V` bulk damping cap:** Solder a `100–220 µF / 25–35 V` standard aluminum electrolytic piggyback across **`C32`** (right pad = `+` `PD_15V`, left pad = `−` `GND`). Do not use a `16 V` cap permanently on `PD_15V` (measured up to `15.2 V`, PD allows `15.75 V`).
  - **Fallback if `C_ff` alone ever fails to stop COT bursting:** Remove `C_ff` and add a Type-3 `LX`→`FB` ripple-injection network (`LX` — `R_inj` — node X — `C_inj` — `VOUT`, with `C_ac` from node X to `FB`; e.g., `R_inj = 220 kΩ`, `C_inj = 1 nF`, `C_ac = 100 pF`, or `R_inj = 2.2 kΩ`, `C_inj = 100 nF`, `C_ac = 44–66 pF`).

### Changes for Next Board Revision
- [ ] **Add `C_ff` (0603) footprints in parallel with `R69`, `R71`, and `R79`** right next to `U14`/`U15`/`U16` pin 5 (`FB`), keeping traces short and away from `LX`. Populate with tuned C0G/NP0 values (or reserve `100 pF–100 nF` after bench qualification on all three rails).
- [ ] **Optionally add DNP Type-3 ripple-injection footprints (`R_inj`, `C_inj`, `C_ac`)** on `U14` and `U15` so COT loop stability is guaranteed even if output capacitor types/ESR change.
- [ ] **Add bulk electrolytic/polymer capacitor footprints on `PD_15V` and `+5 V`:**
  - `PD_15V`: `100–220 µF / 25–35 V` aluminum electrolytic (moderate ESR ~0.2–0.5 Ω to damp USB-C cable LC resonance while keeping turn-on inrush within the 15 V / 3 A PD contract and `CYPD3177` turn-on window).
  - `+5 V`: `220–330 µF / 10–16 V` polymer or electrolytic near `U14` / `U4` power entry.
- [ ] **Evaluate buck IC choice:** Either keep `SY8205FCC` with proper `C_ff` / ripple injection and bulk damping, or consider a pin-compatible / drop-in **forced-CCM (FCCM)** synchronous buck if completely fixed-frequency operation down to zero load is desired (eliminating light-load PFM transitions altogether).
