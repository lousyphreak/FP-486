/* FP486.CFG in the SD card's root: the boot list SeaBIOS reads.
 *
 *   HDD=path    primary master (default HDD.IMG); empty: none
 *   HDD2=path   primary slave (default none)
 *   FDD=path    the floppy image in drive A (default FDD.IMG); empty: none
 *   CD=path     the disc: a .CUE sheet or an ISO image (default CD.CUE or
 *               CD.ISO); empty: none
 *   BOOT=dev    HDD, FDD or CD: the device to boot first (default HDD)
 *   FDDLIST=a,b,...  CDLIST=a,b,...  the images FP486 FDD /NEXT and
 *               FP486 CD /NEXT step through (FP486.EXE only)
 *
 * Paths are on the card, \ separated, 8.3 or long names. ; starts a
 * comment. The BIOS reads at most 4096 bytes of a contiguous file, which
 * cfg_save keeps it.
 */
#ifndef FP486_CFG_H
#define FP486_CFG_H

#define CFG_NAME "FP486.CFG"
#define CFG_MAX_BYTES 4096

/* Reads the file (a missing file is an empty one). NULL or an error. */
const char *cfg_load(void);
/* Makes the next cfg_load read the file again. */
void cfg_forget(void);
/* A key's value, or NULL when the file does not set it. */
const char *cfg_get(const char *key);
/* Sets a key (value NULL removes it), in memory. */
void cfg_set(const char *key, const char *value);
/* Writes the file back if it changed. NULL or an error. */
const char *cfg_save(void);
/* Prints the file. */
void cfg_print(void);

#endif
