#include "ssd.h"
#include <IOKit/IOCFPlugIn.h>
#include <IOKit/storage/nvme/NVMeSMARTLibExternal.h>
#include <string.h>

static uint64_t clamped(const uint64_t value[2]) { return value[1] ? UINT64_MAX : value[0]; }

IOReturn thermo_ssd_read(io_service_t service, thermo_ssd_health *out) {
    memset(out, 0, sizeof(*out));
    IOCFPlugInInterface **plugin = NULL;
    SInt32 score = 0;
    IOReturn result = IOCreatePlugInInterfaceForService(service, kIONVMeSMARTUserClientTypeID, kIOCFPlugInInterfaceID, &plugin, &score);
    if (result != kIOReturnSuccess) return result;
    if (!plugin) return kIOReturnError;
    IONVMeSMARTInterface **smart = NULL;
    HRESULT found = (*plugin)->QueryInterface(plugin, CFUUIDGetUUIDBytes(kIONVMeSMARTInterfaceID), (LPVOID *)&smart);
    if (found != S_OK || !smart) { IODestroyPlugInInterface(plugin); return kIOReturnUnsupported; }

    NVMeSMARTData data;
    memset(&data, 0, sizeof(data));
    result = (*smart)->SMARTReadData(smart, &data);
    if (result == kIOReturnSuccess) {
        /* The log is packed: copy the counters out before taking their address. */
        uint64_t wide[2];
        out->critical_warning = data.CRITICAL_WARNING;
        out->available_spare = data.AVAILABLE_SPARE;
        out->spare_threshold = data.AVAILABLE_SPARE_THRESHOLD;
        out->percentage_used = data.PERCENTAGE_USED;
        out->temperature_kelvin = data.TEMPERATURE;
#define THERMO_COPY(field, source) do { memcpy(wide, (const char *)&data + __builtin_offsetof(NVMeSMARTData, source), sizeof(wide)); out->field = clamped(wide); } while (0)
        THERMO_COPY(units_read, DATA_UNITS_READ);
        THERMO_COPY(units_written, DATA_UNITS_WRITTEN);
        THERMO_COPY(power_cycles, POWER_CYCLES);
        THERMO_COPY(power_on_hours, POWER_ON_HOURS);
        THERMO_COPY(unsafe_shutdowns, UNSAFE_SHUTDOWNS);
        THERMO_COPY(media_errors, MEDIA_ERRORS);
#undef THERMO_COPY
    }
    (*smart)->Release(smart);
    IODestroyPlugInInterface(plugin);
    return result;
}
