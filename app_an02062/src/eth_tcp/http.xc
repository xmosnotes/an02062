// Copyright 2015-2026 XMOS LIMITED.
// This Software is subject to the terms of the XMOS Public Licence: Version 1.

#include <ethernet.h>
#include <print.h>
#include <string.h>
#include <safestring.h>
#include "http.h"
#include "gpio.h"
#include "text.h"
#include "ncm_uip.h"

/* Number of bytes of the request line that are examined, e.g. "GET /?led=15 " */
#define REQ_LEN             32

/* A response other than a script or style sheet is built in the HTTP buffer
 * of its request, which leaves room for the status line and headers. */
#define BODY_SIZE NCM_UIP_BODY_SIZE
static char response[128]; /* The status line and headers */

/* Poll only after the preceding request completes. Keep the last button
 * indication visible if a request fails. */
static const char buttonScript[] =
    "const buttons=document.querySelectorAll('.button');\n"
    "async function pollButtons(){\n"
    " const abort=new AbortController();\n"
    " const timeout=setTimeout(()=>abort.abort(),2000);\n"
    " try{\n"
    "  const r=await fetch('/buttons',{cache:'no-store',signal:abort.signal});\n"
    "  const state=Number(await r.text());\n"
    "  if(r.ok&&Number.isInteger(state))buttons.forEach((badge,i)=>{\n"
    "   const pressed=(state>>i)&1;\n"
    "   badge.textContent=pressed?'Pressed':'Released';\n"
    "   badge.className=pressed?'button on':'button off';\n"
    "  });\n"
    " }catch(e){}finally{clearTimeout(timeout);}\n"
    " setTimeout(pollButtons,250);\n"
    "}\n"
    "setTimeout(pollButtons,250);\n";

/* Keep styling in its own response rather than growing the single-frame page. */
static const char pageStyle[] =
    ":root{font:15px system-ui,sans-serif;color:#d1d3d4;background:#17181a;color-scheme:dark}"
    "body{max-width:760px;margin:40px auto;padding:0 16px}"
    "h1{margin:0;font-size:22px;color:#fff;padding:24px;border-radius:14px;"
    "background:linear-gradient(90deg,#2b9cff,#00c850) bottom/100% 4px no-repeat #25272a}"
    "small{display:block;font-size:11px;font-weight:400;letter-spacing:.1em;"
    "text-transform:uppercase;margin-top:8px;color:#44bbf1}"
    "main{display:grid;grid-template-columns:1fr 1fr;gap:20px}"
    "h2{text-transform:uppercase;font-size:12px;letter-spacing:.12em;"
    "color:#a5abb0;margin:24px 0 10px}"
    "table{width:100%;border-spacing:0;background:#25272a;border-radius:12px;overflow:hidden}"
    "th,td{padding:8px 12px;border-bottom:1px solid #3a3c3f}"
    "tr:last-child>*{border:0}"
    "th{text-align:left;font-weight:400}"
    "td{text-align:right;font-variant-numeric:tabular-nums}"
    ".controls td:nth-child(2){text-align:center}"
    "a,.on,.off{display:inline-block;padding:6px 10px;border-radius:7px;white-space:nowrap}"
    ".on{background:#1e382a;color:#75d598}"
    ".off{background:#36393d;color:#c3c8cc}"
    "a{background:#16324d;color:#44bbf1;text-decoration:none}"
    "a:hover,a:focus{background:#1d4a73}"
    "a:focus-visible{outline:2px solid #44bbf1;outline-offset:2px}"
    "@media(max-width:680px){body{margin:16px auto}main{grid-template-columns:1fr;gap:0}}";

/* The page is built in body[] using these. If the page would exceed the
 * response budget nothing more is added, and buildPage() fails. */
#define PUT(s)              bodyLen = textAppend(body, bodyLen, BODY_SIZE, s)
#define PUT_NUM(n)          bodyLen = textAppendUint(body, bodyLen, BODY_SIZE, n)
/* Keep the markup compact for the HTTP buffer. Each th labels its row, and
 * HTML allows the cell and row end tags to be omitted. */
#define PUT_ROW(name, n)    PUT("<tr><th>" name "<td>"); PUT_NUM(n); PUT("\n")

static int buildPage(char body[])
{
    /* Indexed by the state of an LED or button */
    static const char stateClass[2][4] = {"off", "on"};
    static const char ledState[2][4] = {"Off", "On"};
    static const char buttonState[2][9] = {"Released", "Pressed"};
    unsigned leds = ledsGet();
    unsigned buttons = buttonsGet();

    unsigned bodyLen = 0;

    PUT("<!DOCTYPE html>\n<html lang=en><head><title>XMOS CDC-NCM</title>\n"
        "<meta charset=utf-8><meta name=viewport content=\"width=device-width,initial-scale=1\">\n"
        "<link rel=stylesheet href=\"/style.css\">\n"
        "<script src=\"/buttons.js\" defer></script>\n"
        "</head><body>\n<h1>XMOS CDC-NCM<small>Ethernet over USB</small></h1>\n<main>\n");

    /* Board controls. Each link carries the complete LED mask to apply, so
     * refreshing the page does not change the LEDs again */
    PUT("<section><h2>Board controls</h2>\n<table class=controls>\n");
    for (int i = 0; i < NUM_LEDS; i++) {
        unsigned ledOn = (leds >> i) & 1;
        PUT("<tr><th>LED ");
        PUT_NUM(i);
        PUT("<td><span class=");
        PUT(stateClass[ledOn]);
        PUT(">");
        PUT(ledState[ledOn]);
        PUT("</span><td><a href=\"/?led=");
        PUT_NUM(leds ^ (1 << i));
        PUT("\">Turn ");
        PUT(stateClass[!ledOn]);
        PUT("</a>\n");
    }
    for (int i = 0; i < NUM_BUTTONS; i++) {
        unsigned pressed = (buttons >> i) & 1;
        PUT("<tr><th>Button ");
        PUT_NUM(i);
        PUT("<td><span class=\"button ");
        PUT(stateClass[pressed]);
        PUT("\">");
        PUT(buttonState[pressed]);
        PUT("</span><td>\n");
    }
    PUT("</table></section>\n");

    /* The page shows a snapshot of the counters, refreshed on demand. */
    PUT("<section><h2>Network statistics</h2>\n<table>\n");
    PUT_ROW("Packets received", stats.total_rx_packets);
    PUT_ROW("Packets transmitted", stats.total_tx_packets);
    PUT_ROW("ARP packets received", stats.arp_rx_packets);
    PUT_ROW("TCP packets received", stats.tcp_rx_packets);
    PUT_ROW("UDP packets received", stats.udp_rx_packets);
    PUT_ROW("ICMP packets received", stats.icmp_rx_packets);
    PUT_ROW("Bytes received", stats.total_rx_bytes);
    PUT_ROW("Bytes transmitted", stats.total_tx_bytes);
    PUT("</table>\n<p><a href=\"/\">Refresh counters</a></p></section>\n</main></body></html>\n");
    return bodyLen < BODY_SIZE;
}

/* A response which is a status line alone */
static void sendStatus(const char status[])
{
    ncm_uip_set_response(status, safestrlen(status), "", 0);
}

static void sendTooLong(void)
{
    sendStatus("HTTP/1.0 500 Internal Server Error\r\nContent-Length: 0\r\n\r\n");
}

static void sendNotFound(void)
{
    sendStatus("HTTP/1.0 404 NOT FOUND\r\n\r\n");
}

static void sendResponse(const char content_type[], const char content[])
{
    unsigned n = 0;
    unsigned content_length = safestrlen(content);

    /* No cached button snapshots or stale page state after a reload. */
    n = textAppend(response, n, sizeof(response), "HTTP/1.0 200 OK\r\nContent-Type: ");
    n = textAppend(response, n, sizeof(response), content_type);
    n = textAppend(response, n, sizeof(response),
                   "\r\nCache-Control: no-store\r\nContent-Length: ");
    n = textAppendUint(response, n, sizeof(response), content_length);
    n = textAppend(response, n, sizeof(response), "\r\n\r\n");
    if (n == sizeof(response)) {
        sendTooLong();
        return;
    }
    ncm_uip_set_response(response, n, content, content_length);
}

/* The script or the style sheet. uIP sends it from where it is stored, which
 * leaves the HTTP buffer of its request free for another connection. */
static void sendStatic(const char content_type[], const char content[])
{
    ncm_uip_set_static_response(content_type, content, safestrlen(content));
}

static void sendPage(char body[])
{
    if (buildPage(body))
        sendResponse("text/html", body);
    else
        sendTooLong();
}

static void httpDispatch(unsigned char packet[], unsigned packetLength, char body[])
{
    char request[REQ_LEN];
    unsigned len = (packetLength < REQ_LEN - 1) ? packetLength : REQ_LEN - 1;

    for (unsigned i = 0; i < len; i++) {
        request[i] = packet[i];
    }
    request[len] = 0;

    if (strncmp(request, "GET /buttons ", 13) == 0) {
        char state[12];
        unsigned n = textAppendUint(state, 0, sizeof(state), buttonsGet());
        textAppend(state, n, sizeof(state), "\n");
        sendResponse("text/plain", state);
    } else if (strncmp(request, "GET /buttons.js ", 16) == 0) {
        sendStatic("application/javascript", buttonScript);
    } else if (strncmp(request, "GET /style.css ", 15) == 0) {
        sendStatic("text/css", pageStyle);
    } else if (strncmp(request, "GET /?led=", 10) == 0) {
        /* Set the LEDs from the decimal mask in the URL, then return the page */
        const unsigned maxMask = (1u << NUM_LEDS) - 1;
        unsigned mask = 0;
        int i = 10;
        while (mask <= maxMask && request[i] >= '0' && request[i] <= '9')
            mask = (mask * 10) + (request[i++] - '0');
        if (i > 10 && request[i] == ' ' && mask <= maxMask) {
            ledsSet(mask);
            sendPage(body);
            return;
        }
        sendNotFound();
    } else if (strncmp(request, "GET / ", 6) == 0) {
        sendPage(body);
    } else {
        /* Anything else, e.g. /favicon.ico */
        sendNotFound();
    }
}

void httpProcess(unsigned char request[], unsigned length)
{
    unsafe {
        httpDispatch(request, length, (char *)ncm_uip_response_body());
    }
}
