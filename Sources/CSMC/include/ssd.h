#ifndef THERMO_SSD_H
#define THERMO_SSD_H
#include <IOKit/IOKitLib.h>
#include <stdint.h>

/* The NVMe SMART / health log, reduced to what is shown. 128-bit counters are clamped to 64 bits. */
typedef struct {
    uint8_t critical_warning;
    uint8_t available_spare;
    uint8_t spare_threshold;
    uint8_t percentage_used;
    uint16_t temperature_kelvin;
    uint64_t units_read;
    uint64_t units_written;
    uint64_t power_cycles;
    uint64_t power_on_hours;
    uint64_t unsafe_shutdowns;
    uint64_t media_errors;
} thermo_ssd_health;

/* Read-only and needs no privileges. Blocks on the drive; call off the main thread. */
IOReturn thermo_ssd_read(io_service_t service, thermo_ssd_health *out);
#endif
