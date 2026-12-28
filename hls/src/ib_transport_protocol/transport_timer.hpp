/************************************************
Copyright (c) 2019, Systems Group, ETH Zurich.
All rights reserved.

Redistribution and use in source and binary forms, with or without modification,
are permitted provided that the following conditions are met:

1. Redistributions of source code must retain the above copyright notice,
this list of conditions and the following disclaimer.

2. Redistributions in binary form must reproduce the above copyright notice,
this list of conditions and the following disclaimer in the documentation
and/or other materials provided with the distribution.

3. Neither the name of the copyright holder nor the names of its contributors
may be used to endorse or promote products derived from this software
without specific prior written permission.

THIS SOFTWARE IS PROVIDED BY THE COPYRIGHT HOLDERS AND CONTRIBUTORS "AS IS" AND
ANY EXPRESS OR IMPLIED WARRANTIES, INCLUDING, BUT NOT LIMITED TO,
THE IMPLIED WARRANTIES OF MERCHANTABILITY AND FITNESS FOR A PARTICULAR PURPOSE ARE DISCLAIMED.
IN NO EVENT SHALL THE COPYRIGHT HOLDER OR CONTRIBUTORS BE LIABLE FOR ANY DIRECT, INDIRECT,
INCIDENTAL, SPECIAL, EXEMPLARY, OR CONSEQUENTIAL DAMAGES (INCLUDING, BUT NOT LIMITED TO,
PROCUREMENT OF SUBSTITUTE GOODS OR SERVICES; LOSS OF USE, DATA, OR PROFITS; OR BUSINESS INTERRUPTION)
HOWEVER CAUSED AND ON ANY THEORY OF LIABILITY, WHETHER IN CONTRACT, STRICT LIABILITY,
OR TORT (INCLUDING NEGLIGENCE OR OTHERWISE) ARISING IN ANY WAY OUT OF THE USE OF THIS SOFTWARE,
EVEN IF ADVISED OF THE POSSIBILITY OF SUCH DAMAGE.
************************************************/
#pragma once

#include <iostream>
#include "../axi_utils.hpp"
#include "ib_transport_protocol.hpp"
#include "retransmitter/retransmitter.hpp"
#include <rocev2_config.hpp> //defines MAX_QPS


using namespace hls;

struct event;
struct retransmission;

struct transportTimerEntry
{
	ap_uint<32> time;
	ap_uint<4>	retries;
	bool		active;
};

struct rxTimerUpdate
{
	ap_uint<16> qpn;
	bool stop;
	rxTimerUpdate() {}
	rxTimerUpdate(ap_uint<16> qpn, bool stop)
		:qpn(qpn), stop(stop) {}
};

/*
 * page 352
 * One timer per QP
 * Timer gets started when a WRITE (with AckReqBit) or a READ_REQ is send
 * Timer gets reset everytime a valid ACK is received
 * Timer is stopped when there are no more outstanding requests
 * Maintain a 3-bit retry counter, decrement on timeout, clear on new ACK
 */
// telconic: number of attempts and timeouts come from outside, retryCfg:
// [3:0] attempts, [15:4] timeout of the first three, [31:16] of the later ones, in
// walks through the table (MAX_QPS cycles). After the last attempt the
// retransmitter is told to give up the QP. A new QP context (qpi2timer_reset)
// resets the entry and is passed on, in order with the timeouts.
template <int INSTID = 0>
void transport_timer(	
    stream<rxTimerUpdate>&	rxClearTimer_req,
	stream<ap_uint<24> >&	txSetTimer_req,
	stream<retransmission>&	qpi2timer_reset,
	stream<retransmission>&	timer2retrans_req,
	ap_uint<32>				retryCfg
) {
#pragma HLS PIPELINE II=1
#pragma HLS INLINE off

	ap_uint<4> retryCnt = retryCfg(3, 0);
	ap_uint<32> timeFirst = retryCfg(15, 4);
	ap_uint<32> timeLater = retryCfg(31, 16);

	static transportTimerEntry transportTimerTable[MAX_QPS];
#if defined( __VITIS_HLS__)
	#pragma HLS bind_storage variable=transportTimerTable type=RAM_T2P impl=BRAM
	#pragma HLS aggregate  variable=transportTimerTable compact=bit
#else
	#pragma HLS RESOURCE variable=transportTimerTable core=RAM_T2P_BRAM
	#pragma HLS DATA_PACK variable=transportTimerTable
#endif

	#pragma HLS DEPENDENCE variable=transportTimerTable inter false

	static ap_uint<16>			tt_currPosition = 0;
	static bool tt_WaitForWrite = false;


	ap_uint<16> checkQP;
	static rxTimerUpdate tt_update;
	ap_uint<24> setQP;
	transportTimerEntry entry;
	ap_uint<1> operationSwitch = 0;
	retransmission reset;


	// timer2retrans_req has room for every QP, so this process never waits for the
	// retransmitter (which can wait for this process, through the transmit path)
	if (!qpi2timer_reset.empty())
	{
		qpi2timer_reset.read(reset);
		entry.time = 0;
		entry.retries = 0;
		entry.active = false;
		transportTimerTable[reset.qpn] = entry;
		timer2retrans_req.write(reset);
	}
	else if (!rxClearTimer_req.empty())
	{
		rxClearTimer_req.read(tt_update);
		if (!tt_update.stop)
		{
			transportTimerTable[tt_update.qpn].time = timeFirst;
		}
		else
		{
			transportTimerTable[tt_update.qpn].time = 0;
			transportTimerTable[tt_update.qpn].active = false;
		}
		transportTimerTable[tt_update.qpn].retries = 0;
	}
	else if (!txSetTimer_req.empty())
    {
        // update transportTimerTable with new (timeout) time
        txSetTimer_req.read(setQP);
        if ((setQP - 3 < tt_currPosition) && (tt_currPosition <= setQP))
        {
            tt_currPosition += 5;
        }
		entry = transportTimerTable[setQP];
        if (!entry.active)
        {
            if (entry.retries < RETRANS_S1) {
                entry.time = timeFirst;
            }
            else {
                entry.time = timeLater;
            }
        }
        entry.active = true;
		transportTimerTable[setQP] = entry;
    }
    else
	{
        // perform round robin to check whether it has timed out
		checkQP = tt_currPosition;
        tt_currPosition++;
        if (tt_currPosition >= MAX_QPS)
        {
            tt_currPosition = 0;
        }

		//Get entry from table
		entry = transportTimerTable[checkQP];

        if (entry.active)
        {
            if (entry.time > 0 )
            {
                entry.time--;
            }
            else
            {
                entry.time = 0;
                entry.active = false;

                if (entry.retries < retryCnt)
                {
                    entry.retries++;
                    timer2retrans_req.write(retransmission(checkQP));
                }
                else
                {
                    timer2retrans_req.write(retransmission(checkQP, RT_FAIL, QP_ST_RETRY));
                }
            }
        }

		//write entry back
		transportTimerTable[checkQP] = entry;
	}
}
