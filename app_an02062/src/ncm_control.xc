// Copyright 2026 XMOS LIMITED.
// This Software is subject to the terms of the XMOS Public Licence: Version 1.

/* USB Endpoint 0 task for the CDC-NCM function.
 *
 * Handles NCM class-specific control requests on the Communications interface
 * (interface 0), intercepts `SET_CONFIGURATION`, `SET_INTERFACE` and
 * `GET_INTERFACE` to start/stop the NCM data link (interface 1) and reset data
 * toggles, and delegates all remaining standard requests (descriptor reads,
 * `SET_ADDRESS`, endpoint/device status) to `lib_xud`'s `USB_StandardRequests()`.
 *
 * All mutable transport state lives in `CdcNcmEndpointsHandler` (see
 * `xud_ncm.xc`) and is updated over `ncm_control_if` rather than shared memory. */

#include "xud_device.h"
#include "xud_ncm.h"
#include "ncm_descriptors.h"

/* CDC-ECM / CDC-NCM class-specific request codes (NCM 1.0 section 6.2). */
#define SET_ETHERNET_PACKET_FILTER 0x43
#define GET_NTB_PARAMETERS         0x80
#define GET_NTB_FORMAT             0x83
#define SET_NTB_FORMAT             0x84
#define GET_NTB_INPUT_SIZE         0x85
#define SET_NTB_INPUT_SIZE         0x86
#define GET_CRC_MODE               0x89
#define SET_CRC_MODE               0x8a

/* Bulk data endpoint addresses matching `ncm_descriptors.h`. */
#define EP_ADDR_NCM_DATA_OUT       0x01
#define EP_ADDR_NCM_DATA_IN        0x82

/* Handle a CDC-NCM class request targeted at an interface. Returning
 * `XUD_RES_ERR` causes `Endpoint0()` to STALL the control pipe. */
static XUD_Result_t class_request(XUD_ep ep_out, XUD_ep ep_in,
                                  USB_SetupPacket_t sp, unsigned type,
                                  unsigned alternate, unsigned &input_size,
                                  client interface ncm_control_if control)
{
    unsigned data_words[18] = {0}; /* One 64-byte EP0 OUT packet plus XUD CRC/word slack. */
    unsigned char data[64];
    unsigned length;

    /* Class requests are valid only on the NCM Communications interface (0). */
    if (sp.wIndex != 0)
        return XUD_RES_ERR;

    if (type == USB_BMREQ_D2H_CLASS_INT && sp.wValue == 0) {
        switch (sp.bRequest) {
        /* 28-byte NTB parameter structure (NCM 1.0 Table 6-3). Both RX and TX
         * align the IP payload after the 14-byte Ethernet header to 4 bytes
         * (divisor = 4, remainder = 0) and align NDPs to 4 bytes. */
        case GET_NTB_PARAMETERS:
            if (!sp.wLength)
                return XUD_RES_ERR;
            ncm_put16(data, 28);                    /* wLength */
            ncm_put16(data + 2, 1);                 /* bmNtbFormatsSupported: NTB-16 only */
            ncm_put32(data + 4, NCM_NTB_MAX_SIZE);  /* dwNtbInMaxSize */
            ncm_put16(data + 8, 4);                 /* wNdpInDivisor */
            ncm_put16(data + 10, 0);                /* wNdpInPayloadRemainder */
            ncm_put16(data + 12, 4);                /* wNdpInAlignment */
            ncm_put16(data + 14, 0);                /* reserved */
            ncm_put32(data + 16, NCM_NTB_MAX_SIZE); /* dwNtbOutMaxSize */
            ncm_put16(data + 20, 4);                /* wNdpOutDivisor */
            ncm_put16(data + 22, 0);                /* wNdpOutPayloadRemainder */
            ncm_put16(data + 24, 4);                /* wNdpOutAlignment */
            ncm_put16(data + 26, NCM_MAX_DATAGRAMS);/* wNtbOutMaxDatagrams */
            return XUD_DoGetRequest(ep_out, ep_in, data, 28, sp.wLength);

        /* Return the host's currently negotiated `dwNtbInMaxSize` (4 bytes;
         * extended 8-byte datagram-count form is not advertised in `bmNetworkCapabilities`). */
        case GET_NTB_INPUT_SIZE:
            if (sp.wLength != 4)
                return XUD_RES_ERR;
            ncm_put32(data, input_size);
            return XUD_DoGetRequest(ep_out, ep_in, data, 4, sp.wLength);

        /* NTB-16 (format 0) and CRC disabled (mode 0) are the only modes supported. */
        case GET_NTB_FORMAT:
        case GET_CRC_MODE:
            if (sp.wLength != 2)
                return XUD_RES_ERR;
            ncm_put16(data, 0);
            return XUD_DoGetRequest(ep_out, ep_in, data, 2, sp.wLength);
        }
    } else if (type == USB_BMREQ_H2D_CLASS_INT) {
        switch (sp.bRequest) {
        /* Host sets the maximum NTB size it can receive on bulk IN (2048..NCM_NTB_MAX_SIZE).
         * Read the 4-byte `dwNtbInMaxSize` data stage and ask the endpoint task
         * to apply it; STALL if out of range or if an IN NTB is in flight with
         * a different limit. */
        case SET_NTB_INPUT_SIZE: {
            if (sp.wValue || sp.wLength != 4)
                return XUD_RES_ERR;
            XUD_Result_t result = XUD_GetBuffer(ep_out, (data_words, unsigned char[]), length);
            if (result != XUD_RES_OKAY)
                return result;
            if (length != 4)
                return XUD_RES_ERR;
            unsigned size = ncm_get32((data_words, unsigned char[]));
            if (!control.set_input_size(size))
                return XUD_RES_ERR;
            input_size = size;
            return XUD_DoSetRequestStatus(ep_in);
        }

        /* Accept selecting the sole supported NTB-16 format (0) or no-CRC mode (0),
         * which NCM 1.0 allows only while the data interface is at alternate setting 0. */
        case SET_NTB_FORMAT:
        case SET_CRC_MODE:
            if (sp.wValue || sp.wLength || alternate)
                return XUD_RES_ERR;
            return XUD_DoSetRequestStatus(ep_in);

        /* Advertised in `bmNetworkCapabilities` so that hosts can bridge the
         * interface: accept any valid 5-bit filter mask as a no-op. The device
         * sends only its own frames, so there is nothing to filter. */
        case SET_ETHERNET_PACKET_FILTER:
            if (sp.wLength || (sp.wValue & ~0x1f))
                return XUD_RES_ERR;
            return XUD_DoSetRequestStatus(ep_in);
        }
    }
    return XUD_RES_ERR;
}

void Endpoint0(chanend c_out, chanend c_in, client interface ncm_control_if control)
{
    XUD_ep ep_out = XUD_InitEp(c_out);
    XUD_ep ep_in = XUD_InitEp(c_in);
    XUD_BusSpeed_t speed = XUD_SPEED_HS;
    unsigned configured = 0, alternate = 0, input_size = NCM_NTB_MAX_SIZE;

    while (1) {
        USB_SetupPacket_t sp;
        XUD_Result_t result = USB_GetSetupPacket(ep_out, ep_in, sp);
        if (result == XUD_RES_OKAY) {
            unsigned type = (sp.bmRequestType.Direction << 7) |
                            (sp.bmRequestType.Type << 5) | sp.bmRequestType.Recipient;
            int handled = 0;

            if (type == USB_BMREQ_D2H_CLASS_INT || type == USB_BMREQ_H2D_CLASS_INT) {
                result = configured ? class_request(ep_out, ep_in, sp, type,
                                          alternate, input_size, control) : XUD_RES_ERR;
                handled = 1;

            /* Reset the selected interface's endpoint toggles per USB 2.0
             * section 9.1.1.5, even if its alternate setting does not change. */
            } else if (type == USB_BMREQ_H2D_STANDARD_INT && sp.bRequest == USB_SET_INTERFACE) {
                handled = 1;
                result = XUD_RES_ERR;
                if (configured && sp.wLength == 0 &&
                    ((sp.wIndex == 0 && sp.wValue == 0) ||
                     (sp.wIndex == 1 && sp.wValue <= 1))) {
                    if (sp.wIndex == 1) {
                        alternate = sp.wValue;
                        XUD_ResetEpStateByAddr(EP_ADDR_NCM_DATA_OUT);
                        XUD_ResetEpStateByAddr(EP_ADDR_NCM_DATA_IN);
                        control.set_link(configured, alternate);
                    } else {
                        control.reset_notification_toggle();
                    }
                    result = XUD_DoSetRequestStatus(ep_in);
                }

            /* `GET_INTERFACE`: report the active alternate setting for interface 0 or 1. */
            } else if (type == USB_BMREQ_D2H_STANDARD_INT && sp.bRequest == USB_GET_INTERFACE) {
                handled = 1;
                result = XUD_RES_ERR;
                if (configured && sp.wIndex <= 1 && !sp.wValue && sp.wLength == 1) {
                    unsigned char value[1] = {sp.wIndex == 1 ? alternate : 0};
                    result = XUD_DoGetRequest(ep_out, ep_in, value, 1, sp.wLength);
                }

            /* `SET_CONFIGURATION`: entering or leaving configuration 1 resets
             * data alt-setting to 0 and `dwNtbInMaxSize` to its default, then
             * delegates to `USB_StandardRequests()` to record the configuration
             * and complete the status stage. */
            } else if (type == USB_BMREQ_H2D_STANDARD_DEV && sp.bRequest == USB_SET_CONFIGURATION) {
                handled = 1;
                result = XUD_RES_ERR;
                if (!sp.wIndex && !sp.wLength && sp.wValue <= 1) {
                    configured = sp.wValue;
                    alternate = 0;
                    input_size = NCM_NTB_MAX_SIZE;
                    control.set_link(configured, alternate);
                    control.set_input_size(input_size);
                    unsafe {
                        result = USB_StandardRequests(ep_out, ep_in, devDesc, sizeof(devDesc),
                            cfgDescHs, sizeof(cfgDescHs), null, 0, cfgDescFs, sizeof(cfgDescFs),
                            stringDescriptors, 4, sp, speed);
                    }
                }
            }

            /* Standard descriptor, address and status requests go to `lib_xud`
             * (which STALLs unsupported requests itself). Requests intercepted
             * above that failed validation (`result == XUD_RES_ERR`) are
             * STALLed explicitly here. */
            if (!handled) {
                unsafe {
                    result = USB_StandardRequests(ep_out, ep_in, devDesc, sizeof(devDesc),
                        cfgDescHs, sizeof(cfgDescHs), null, 0, cfgDescFs, sizeof(cfgDescFs),
                        stringDescriptors, 4, sp, speed);
                }
            } else if (result == XUD_RES_ERR) {
                XUD_SetStall(ep_out);
                XUD_SetStall(ep_in);
            }
        }

        /* Bus reset or suspend/resume notification on EP0. Record the newly
         * negotiated bus speed on reset so `USB_StandardRequests()` serves the
         * matching HS or FS configuration descriptor. */
        if (result == XUD_RES_UPDATE) {
            XUD_BusState_t state = XUD_GetBusState(ep_out, ep_in);
            if (state == XUD_BUS_RESET) {
                speed = XUD_ResetEndpoint(ep_out, ep_in);
                configured = alternate = 0;
                input_size = NCM_NTB_MAX_SIZE;
            } else {
                XUD_AckBusState(ep_out, ep_in);
            }
        }
    }
}
