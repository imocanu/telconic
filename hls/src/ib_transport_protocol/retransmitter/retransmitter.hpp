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

#include "../../axi_utils.hpp"
#include "../ib_transport_protocol.hpp"
using namespace hls;

const uint32_t META_TABLE_SIZE = 2000;

struct retransEvent;

struct rxTimerUpdate
{
	ap_uint<16> qpn;
	bool stop;
	rxTimerUpdate() {}
	rxTimerUpdate(ap_uint<16> qpn, bool stop)
		:qpn(qpn), stop(stop) {}
};

struct retransUpdate
{
	ap_uint<16> qpn;
	ap_uint<24> latest_acked_req; //TODO rename?
    ibOpCode op_code;
	retransUpdate() {}
	retransUpdate(ap_uint<16> qpn, ap_uint<24> psn, ibOpCode op_code)
		:qpn(qpn), latest_acked_req(psn), op_code(op_code) {}
};

struct retransRdInit
{
    ap_uint<64> laddr;
    ap_uint<1>  lst;
    ap_uint<1>  host;
    bool        valid; // telconic: false: there is no such READ (any more), or it has no data
    retransRdInit() {}
    retransRdInit(ap_uint<64> laddr, ap_uint<1> lst, ap_uint<1> host, bool valid)
        :laddr(laddr), lst(lst), host(host), valid(valid) {}
};

// telconic: RT_FAIL: give up the QP, RT_RESET: the QP context was written. Both
// remove all requests of the QP from the table and report them as failed.
typedef enum {RT_RETRY, RT_FAIL, RT_RESET} retransOp;

// telconic: state of a QP (telconic_pkg: CQE_ST_*)
const ap_uint<3> QP_ST_OK      = 0;
const ap_uint<3> QP_ST_RETRY   = 2;	// no answer after the last attempt
const ap_uint<3> QP_ST_REMOTE  = 3;	// refused by the other side (NAK)
const ap_uint<3> QP_ST_FLUSH   = 4;	// removed by software

struct retransmission
{
	ap_uint<16> qpn;
	ap_uint<24> psn;
	retransOp	op;
	ap_uint<3>	status;
	//bool		implicit; //TODO or remove
	retransmission() {}
	retransmission(ap_uint<16> qpn)
		:qpn(qpn), psn(0), op(RT_RETRY), status(QP_ST_OK) {}
	retransmission(ap_uint<16> qpn, ap_uint<24> psn)
		:qpn(qpn), psn(psn), op(RT_RETRY), status(QP_ST_OK) {}
	retransmission(ap_uint<16> qpn, retransOp op, ap_uint<3> status)
		:qpn(qpn), psn(0), op(op), status(status) {}
};

struct retransMeta
{
	ap_uint<16> qpn;
	ap_uint<24> psn;
	ibOpCode	opCode;
	retransMeta() {}
	retransMeta(ap_uint<16> qpn, ap_uint<24> psn, ibOpCode op)
		:qpn(qpn), psn(psn), opCode(op){}
};

struct retransAddrLen
{
	ap_uint<64> localAddr;
	ap_uint<64> remoteAddr;
	ap_uint<32> length;
    ap_uint<1>  lst;
    ap_uint<4>  offs;
    ap_uint<1>  host;
	ap_uint<32> imm;
	retransAddrLen() {}
	retransAddrLen(ap_uint<64> laddr, ap_uint<64> raddr, ap_uint<32> len, ap_uint<1> lst, ap_uint<4> offs, ap_uint<1> host, ap_uint<32> imm)
		:localAddr(laddr), remoteAddr(raddr), length(len), lst(lst), offs(offs), host(host), imm(imm) {}
};

struct retransEntry
{
	ap_uint<16> qpn;
	ap_uint<24> psn;
	ibOpCode	opCode;
	ap_uint<64> localAddr;
	ap_uint<64> remoteAddr;
	ap_uint<32> length;
    ap_uint<1>  lst;
    ap_uint<4>  offs;
    ap_uint<1>  host;
	ap_uint<32> imm;
	retransEntry() {}
	retransEntry(retransMeta meta, retransAddrLen addrlen)
		:qpn(meta.qpn), psn(meta.psn), opCode(meta.opCode), localAddr(addrlen.localAddr), remoteAddr(addrlen.remoteAddr), length(addrlen.length), lst(addrlen.lst), offs(addrlen.offs), host(addrlen.host), imm(addrlen.imm) {}
};

struct retransPointerEntry
{
	ap_uint<16>	head;
	ap_uint<16> tail;
	bool valid;
	bool failed; // telconic: the QP was given up; its requests fail at once
	// telconic: the data of the first READ is missing, but the other side already
	// answered a request with the PSN acked
	bool ackedValid;
	bool resentValid; // READs were sent again because of that, up to the PSN resent
	ap_uint<24> acked;
	ap_uint<24> resent;
};

typedef enum {INSERT, RELEASE, RX_RETRANS, TIMER_RETRANS} retransOperation ;

struct pointerMeta
{
	retransOperation	op;
	//ap_uint<16>			qpn;
	ap_uint<24>			psn;
	retransPointerEntry entry;
	pointerMeta() {}
	pointerMeta(retransOperation op, ap_uint<24> psn, retransPointerEntry e)
		:op(op), psn(psn), entry(e) {}
};

struct pointerUpdate
{
	ap_uint<16>	qpn;
	retransPointerEntry entry;
	pointerUpdate() {}
	pointerUpdate(ap_uint<16> qpn, retransPointerEntry e)
		:qpn(qpn), entry(e) {}
};

struct retransMetaEntry
{
	ap_uint<24> psn;
	ap_uint<16> next;
	ibOpCode	opCode;
	ap_uint<64> localAddr;
	ap_uint<64> remoteAddr;
	ap_uint<32> length;
    ap_uint<1>  lst;
    ap_uint<4>  offs;
    ap_uint<1>  host;
	ap_uint<32> imm;
	bool valid;
	bool isTail;
	retransMetaEntry() {}
	retransMetaEntry(retransEntry& e)
		:psn(e.psn), next(0), opCode(e.opCode), localAddr(e.localAddr), remoteAddr(e.remoteAddr), length(e.length), lst(e.lst), offs(e.offs), host(e.host), imm(e.imm), valid(true), isTail(true) {}
	retransMetaEntry(ap_uint<16> next)
		:next(next) {}
};

struct retransMetaReq
{
	ap_uint<16> idx;
	retransMetaEntry entry;
	bool write;
	bool append;
	retransMetaReq() {}
	retransMetaReq(ap_uint<16> idx)
		:idx(idx), write(false),  append(false) {}
	retransMetaReq(ap_uint<16> idx, ap_uint<16> next)
		:idx(idx), entry(retransMetaEntry(next)), write(false), append(true) {}
	retransMetaReq(ap_uint<16> idx, retransMetaEntry e)
		:idx(idx), entry(e), write(true), append(false) {}
};

struct pointerReq
{
	ap_uint<16>	qpn;
	bool		lock;
	pointerReq() {}
	pointerReq(ap_uint<16> qpn)
		:qpn(qpn), lock(false) {}
	pointerReq(ap_uint<16> qpn, bool l)
		:qpn(qpn), lock(l) {}
};

/*********************IMPLEMENTATION*********************/

template <int INSTID = 0>
void retrans_pointer_table(	
    stream<pointerReq>&			    pointerReqFifo,
	stream<pointerUpdate>&			pointerUpdFifo,
	stream<retransPointerEntry>& 	pointerRspFifo)
{
#pragma HLS PIPELINE II=1
#pragma HLS INLINE off

	static retransPointerEntry ptr_table[MAX_QPS];
#if defined( __VITIS_HLS__)
	#pragma HLS bind_storage variable=ptr_table type=RAM_1P impl=LUTRAM
#else
	#pragma HLS RESOURCE variable=ptr_table core=RAM_T2P_BRAM
#endif

	static ap_uint<16> pt_lockedQP;
	static bool pt_isLocked = false;
	static bool pt_wait = false;
	static pointerReq pt_req;

	pointerUpdate upd;

	if (!pointerUpdFifo.empty())
	{
		pointerUpdFifo.read(upd);
		ptr_table[upd.qpn] = upd.entry;
		if (pt_lockedQP == upd.qpn)
		{
			// clear up lock
			pt_isLocked = false;
		}
	}
	else if (!pointerReqFifo.empty() && !pt_wait)
	{
		pointerReqFifo.read(pt_req);
		if (pt_req.lock && pt_isLocked)
		{
			// another lock queing up, waiting for an upd to clear prev lock
			pt_wait = true;
		}
		else
		{
			pointerRspFifo.write(ptr_table[pt_req.qpn]);
			if (pt_req.lock)
			{
				// lock is claim, can only read, cannot write
				pt_isLocked = true;
				pt_lockedQP = pt_req.qpn;
			}
		}
	}
	else if (pt_wait && !pt_isLocked)
	{
		// prev lock cleared
		pointerRspFifo.write(ptr_table[pt_req.qpn]);
		pt_isLocked = true;
		pt_lockedQP = pt_req.qpn;
		pt_wait = false;
	}
}

template <int INSTID = 0>
void retrans_meta_table(stream<retransMetaReq>&		meta_upd_req,
						stream<retransMetaEntry>&		meta_rsp)
{
#pragma HLS PIPELINE II=1
#pragma HLS INLINE off

	static retransMetaEntry meta_table[META_TABLE_SIZE];
#if defined( __VITIS_HLS__)
	#pragma HLS bind_storage variable=meta_table type=RAM_T2P impl=BRAM
#else
	#pragma HLS RESOURCE variable=meta_table core=RAM_T2P_BRAM
#endif
	#pragma HLS DEPENDENCE variable=meta_table inter false
	// telconic: a table that reads as 0 after a reset needs one register for each entry and
	// field, about 25,000 LUTs. The reset is not needed: an entry is always written before
	// something points to it, and the pointers (retrans_pointer_table) are reset.
	#pragma HLS reset variable=meta_table off

	retransMetaReq req;

    if (!meta_upd_req.empty())
    {
        meta_upd_req.read(req);
        if (req.write)
        {
            meta_table[req.idx] = req.entry;
        }
        else if (req.append)
        {
            meta_table[req.idx].next = req.entry.next;
            meta_table[req.idx].isTail = false;
        }
        else
        {
            meta_rsp.write(meta_table[req.idx]);
        }
    }
}

/*
 * telconic: this process reports all finished requests (retrans2ack):
 *   - An ACK finishes every WRITE and SEND up to its PSN, so a lost ACK is made
 *     up for by the next one. It cannot finish a READ, whose data is missing.
 *   - The last response packet finishes a READ. Only the next missing packet of
 *     the first READ is stored (retrans2rx_init), and only it restarts the timer.
 *   - An answer to something behind a missing packet of a READ shows that it was
 *     lost: READs up to this answer are sent again, each of them once. If this
 *     does not help, the timeout does it. The answer is remembered (acked) for the WRITEs and
 *     SENDs behind the READ, which are not sent again.
 *   - RT_FAIL and RT_RESET finish all requests of the QP with an error.
 */
template <int INSTID = 0>
void process_retransmissions(
	stream<retransUpdate>&	        rx2retrans_upd,
    stream<retransRdInit>&          retrans2rx_init,
	stream<retransmission>&         rx2retrans_req,
	stream<retransmission>&         timer2retrans_req,
	stream<retransEntry>&	        tx2retrans_insertRequest,
	stream<pointerReq>&				pointerReqFifo,
	stream<pointerUpdate>&			pointerUpdFifo,
	stream<retransPointerEntry>& 	pointerRspFifo, //TODO reorder
	stream<retransMetaReq>&			metaReqFifo,
	stream<retransMetaEntry>&		metaRspFifo,
	stream<ap_uint<16> >&			freeListFifo,
	stream<ap_uint<16> >&			releaseFifo,
	stream<retransEvent>&			retrans2event,
	stream<ackMeta>&				retrans2ack,
	stream<rxTimerUpdate>&			rxClearTimer_req
) {
#pragma HLS PIPELINE II=1
#pragma HLS INLINE off

	enum retransStateType {MAIN, INSERT_0, INSERT_1, UPDATE_0, UPDATE_1, UPDATE_2, RETRANS_0, RETRANS_1, RETRANS_2, TIMER_RETRANS_0, FLUSH_0, FLUSH_1, FLUSH_END};
	static retransStateType rt_state = MAIN;
	static retransUpdate update;
	static ap_uint<16> curr;
	static ap_uint<16> newMetaIdx;
	static retransEntry insert;
	static retransmission retrans;
	static retransMetaEntry meta; //TODO register needed??
	static retransPointerEntry ptrMeta;
	static bool replay;		// finish what a remembered answer covers
	static bool reached;	// UPDATE_1 to UPDATE_2
	static bool isRead;
	static bool isEnd;
	static bool match;
	static bool last;
	static bool newest;
	static bool sent;
	static bool bounded;	// send again up to update.latest_acked_req only

	switch (rt_state)
	{
	case MAIN:
		if (!rx2retrans_upd.empty())
		{
			rx2retrans_upd.read(update);
			pointerReqFifo.write(pointerReq(update.qpn, true)); // enquire whether we have previous req for this qpn
			replay = false;
			rt_state = UPDATE_0;
			std::cout << std::hex << "[PROCESS RETRANSMISSION " << INSTID << "]: updating " << update.latest_acked_req << std::endl;
		}
		else if (!rx2retrans_req.empty())
		{
			rx2retrans_req.read(retrans);
			bounded = false;
			std::cout << "[PROCESS RETRANSMISSION " << INSTID << "]: RX Retransmit triggered!!" << std::endl;
			// only the list update needs the lock
			pointerReqFifo.write(pointerReq(retrans.qpn, retrans.op != RT_RETRY));
			rt_state = (retrans.op == RT_RETRY) ? RETRANS_0 : FLUSH_0;
			if (retrans.op != RT_RETRY)
			{
				// from here on no further request is accepted
				retrans2ack.write(ackMeta(retrans.qpn, retrans.status, 0));
			}
		}
		else if (!timer2retrans_req.empty())
		{
			std::cout << "[PROCESS RETRANSMISSION " << INSTID << "]: TIMER Retransmit triggered!!" << std::endl;
			timer2retrans_req.read(retrans);
			bounded = false;
			// Uses always head psn
			pointerReqFifo.write(pointerReq(retrans.qpn, retrans.op != RT_RETRY));
			rt_state = (retrans.op == RT_RETRY) ? TIMER_RETRANS_0 : FLUSH_0;
			if (retrans.op != RT_RETRY)
			{
				retrans2ack.write(ackMeta(retrans.qpn, (retrans.op == RT_FAIL) ? retrans.status : QP_ST_FLUSH, 0));
			}
		}
		else if (!tx2retrans_insertRequest.empty() && !freeListFifo.empty())
		{
			newMetaIdx = freeListFifo.read();					// check whether we still have place to insert into `retrans meta table`
			tx2retrans_insertRequest.read(insert);
			pointerReqFifo.write(pointerReq(insert.qpn, true));	// enquire whether we have previous req for this qpn
			rt_state = INSERT_0;
			std::cout << "[PROCESS RETRANSMISSION " << INSTID << "]: inserting new meta, psn " << std::hex << insert.psn << ", occupying pointer " << newMetaIdx << std::endl;
		}
		break;
	case INSERT_0:
		if (!pointerRspFifo.empty())
		{
			pointerRspFifo.read(ptrMeta);
			if (ptrMeta.failed)
			{
				// telconic: this request was already on its way
				retrans2ack.write(ackMeta((insert.opCode == RC_RDMA_READ_REQUEST) ? RC_RDMA_READ_RESP_ONLY : RC_ACK,
					insert.qpn, insert.host, insert.localAddr(51,48), insert.localAddr(53,52), insert.lst, 1));
				releaseFifo.write(newMetaIdx);
				pointerUpdFifo.write(pointerUpdate(insert.qpn, ptrMeta));
				rt_state = MAIN;
			}
			else if (!ptrMeta.valid)
			{
				// First request for this qpn, write into both `Retrans Pointer Table`, `Retrans Meta Table`
				ptrMeta.valid = true;
				ptrMeta.ackedValid = false;
				ptrMeta.resentValid = false;
				ptrMeta.head = newMetaIdx;
				ptrMeta.tail = newMetaIdx;
				metaReqFifo.write(retransMetaReq(newMetaIdx, retransMetaEntry(insert)));
				pointerUpdFifo.write(pointerUpdate(insert.qpn, ptrMeta));
				rt_state = MAIN;
				std::cout << "[PROCESS RETRANSMISSION " << INSTID << "]: inserting new entry at qpn " << insert.qpn << ", last " << insert.lst << std::endl;
			}
			else
			{
				// Update the existing "tail" entry in `Retrans Meta Table` with next=newMetaIdx
				metaReqFifo.write(retransMetaReq(ptrMeta.tail, newMetaIdx));
				// Update the tail pointer to the next index in `Retrans Meta Table`
				ptrMeta.tail = newMetaIdx;
				rt_state = INSERT_1;
				std::cout << "[PROCESS RETRANSMISSION " << INSTID << "]: appending entry at qpn " << insert.qpn << std::endl;
			}
		}
		break;
	case INSERT_1:
		// Add new entry into `Retrans Meta Table`
		metaReqFifo.write(retransMetaReq(newMetaIdx, retransMetaEntry(insert)));
		// updates `Retrans Pointer Table` with new "tail"
		pointerUpdFifo.write(pointerUpdate(insert.qpn, ptrMeta));
		rt_state = MAIN;
		break;
	case UPDATE_0:
		if (!pointerRspFifo.empty())
		{
            std::cout << "[PROCESS RETRANSMISSION " << INSTID << "]: state UPDATE_0 init entry" << std::endl;
			pointerRspFifo.read(ptrMeta);
			if (ptrMeta.valid)
			{
                std::cout << "[PROCESS RETRANSMISSION " << INSTID << "]: state UPDATE_0 valid meta entry" << std::endl;
				// Enquire the first uncleared index (head) in `Retrans Meta Table`
				metaReqFifo.write(retransMetaReq(ptrMeta.head));
				curr = ptrMeta.head;
				rt_state = UPDATE_1;
			}
			else
			{
				// this should not happen
				std::cout << "[PROCESS RETRANSMISSION " << INSTID << "]: state UPDATE_0 invalid meta entry" << std::endl;
				// Release lock
				pointerUpdFifo.write(pointerUpdate(update.qpn, ptrMeta));
				// telconic: rx_exh_fsm waits for an answer
				if (update.op_code != RC_ACK)
				{
					retrans2rx_init.write(retransRdInit(0, 0, 0, false));
				}
				rt_state = MAIN;
			}
		}
		break;
	case UPDATE_1:
		if (!metaRspFifo.empty())
		{
			metaRspFifo.read(meta);
			ap_uint<24> ahead = update.latest_acked_req - meta.psn; // MSB: the entry is newer than the answer
			ap_uint<24> newer = update.latest_acked_req - ptrMeta.acked;
			reached = (ahead[23] == 0);
			isRead = (meta.opCode == RC_RDMA_READ_REQUEST);
			isEnd = (update.op_code == RC_RDMA_READ_RESP_LAST || update.op_code == RC_RDMA_READ_RESP_ONLY);
			match = isRead && update.op_code != RC_ACK && ahead == 0 && isEnd == (meta.length <= PMTU);
			last = meta.isTail || ahead == 0;
			newest = !ptrMeta.ackedValid || newer[23] == 0;
			ap_uint<24> since = ptrMeta.resent - meta.psn;
			sent = ptrMeta.resentValid && since[23] == 0;
			rt_state = UPDATE_2;
		}
		break;
	case UPDATE_2:
		{
			ap_uint<64> rspAddr = meta.localAddr;
			bool isResp = (update.op_code != RC_ACK);
			retransMetaReq metaReq(meta.next);
			bool metaWrite = false;
			bool more = false;
			bool resend = false;

			if (reached && !isRead)
			{
				// WRITE or SEND, also in front of an answered READ
				retrans2ack.write(ackMeta(RC_ACK, update.qpn, meta.host, meta.localAddr(51,48), meta.localAddr(53,52), meta.lst, 0));
				releaseFifo.write(ptrMeta.head);
				ptrMeta.head = meta.next;
				ptrMeta.valid = !meta.isTail;
				more = !last;
			}
			else if (match && !isEnd)
			{
				// Packet update: a retransmission asks for the rest only
				meta.localAddr += PMTU;
				meta.remoteAddr += PMTU;
				meta.length -= PMTU;
				meta.psn += 1;
				metaReq = retransMetaReq(ptrMeta.head, retransMetaEntry(meta));
				metaWrite = true;
			}
			else if (match)
			{
				retrans2ack.write(ackMeta(update.op_code, update.qpn, meta.host, meta.localAddr(51,48), meta.localAddr(53,52), meta.lst, 0));
				releaseFifo.write(ptrMeta.head);
				ptrMeta.head = meta.next;
				ptrMeta.valid = !meta.isTail;
				more = !meta.isTail && ptrMeta.ackedValid;
			}
			else if (reached)
			{
				// data of this READ is missing
				if (newest)
				{
					ptrMeta.acked = update.latest_acked_req;
				}
				ptrMeta.ackedValid = true;
				if (!sent)
				{
					resend = true;
					ptrMeta.resentValid = true;
					ptrMeta.resent = update.latest_acked_req;
				}
			}
			else if (replay)
			{
				ptrMeta.ackedValid = false;
				ptrMeta.resentValid = false;
			}

			// Address forwarding, one answer for each response packet
			if (isResp && (match || !more))
			{
				retrans2rx_init.write(match ? retransRdInit(rspAddr, isEnd ? meta.lst : ap_uint<1>(0), meta.host, meta.length != 0) : retransRdInit(0, 0, 0, false));
			}
			if (match || (reached && !isRead && !replay && !more))
			{
				rxClearTimer_req.write(rxTimerUpdate(update.qpn, false));
			}

			if (more)
			{
				metaWrite = true;
				rt_state = UPDATE_1;
				if (match)
				{
					update.op_code = RC_ACK;
					update.latest_acked_req = ptrMeta.acked;
					replay = true;
				}
			}
			else
			{
				// update the pointers and release the lock
				pointerUpdFifo.write(pointerUpdate(update.qpn, ptrMeta));
				rt_state = MAIN;
				if (resend)
				{
					retrans.qpn = update.qpn;
					bounded = true;
					metaReq = retransMetaReq(ptrMeta.head);
					metaWrite = true;
					rt_state = RETRANS_2;
				}
			}
			if (metaWrite)
			{
				metaReqFifo.write(metaReq);
			}
		}
		break;
	case FLUSH_0:
		if (!pointerRspFifo.empty())
		{
			pointerRspFifo.read(ptrMeta);
			if (ptrMeta.valid)
			{
				metaReqFifo.write(retransMetaReq(ptrMeta.head));
				rt_state = FLUSH_1;
			}
			else
			{
				rt_state = FLUSH_END;
			}
		}
		break;
	case FLUSH_1:
		if (!metaRspFifo.empty())
		{
			metaRspFifo.read(meta);
			retrans2ack.write(ackMeta((meta.opCode == RC_RDMA_READ_REQUEST) ? RC_RDMA_READ_RESP_ONLY : RC_ACK,
				retrans.qpn, meta.host, meta.localAddr(51,48), meta.localAddr(53,52), meta.lst, 1));
			releaseFifo.write(ptrMeta.head);
			ptrMeta.head = meta.next;
			if (meta.isTail)
			{
				rt_state = FLUSH_END;
			}
			else
			{
				metaReqFifo.write(retransMetaReq(meta.next));
			}
		}
		break;
	case FLUSH_END:
		// the list is empty
		ptrMeta.valid = false;
		ptrMeta.ackedValid = false;
		ptrMeta.resentValid = false;
		ptrMeta.failed = (retrans.status != QP_ST_OK);
		pointerUpdFifo.write(pointerUpdate(retrans.qpn, ptrMeta));
		if (retrans.op == RT_RESET)
		{
			retrans2ack.write(ackMeta(retrans.qpn, retrans.status, 1));
		}
		rt_state = MAIN;
		break;
	case RETRANS_0:
		if (!pointerRspFifo.empty())
		{
			std::cout << "[PROCESS RETRANSMISSION " << INSTID << "]: NAK, retransmitting qpn " << retrans.qpn << std::endl;
			pointerRspFifo.read(ptrMeta);
			rt_state = MAIN;
			if (ptrMeta.valid)
			{
				// Enquire the first uncleared index (head) in `Retrans Meta Table`
				metaReqFifo.write(retransMetaReq(ptrMeta.head));
				curr = ptrMeta.head;
				rt_state = RETRANS_1;
				rxClearTimer_req.write(rxTimerUpdate(retrans.qpn, false));
			}
		}
		break;
	case RETRANS_1:
		// loop until we get the psn "head" for retransmission
		if (!metaRspFifo.empty())
		{
			metaRspFifo.read(meta);
			rt_state = MAIN;
			if (meta.valid)
			{
				if (meta.isTail)
				{
					// this should ideally not happen
					// requested retransmission psn not stored
					std::cout << "[PROCESS RETRANSMISSION " << INSTID << "]: state RETRANS_1 trying to retransmit psn that is ACKed" << std::endl;
					rt_state = MAIN;
				}
				else
				{
					// traversing the list
					metaReqFifo.write(retransMetaReq(meta.next));
				}

				// check if we should start retransmitting
				if (meta.psn == retrans.psn)
				{
					std::cout << std::hex << "[PROCESS RETRANSMISSION " << INSTID << "]: retransmitting psn " << meta.psn << std::endl;
					retrans2event.write(retransEvent(meta.opCode, retrans.qpn, meta.localAddr, meta.remoteAddr, meta.length, meta.psn, meta.lst, meta.offs, meta.imm));
					if (!meta.isTail)
					{
						rt_state = RETRANS_2;
					}
				}
				// telconic: not behind the last entry, where no answer would come
				else if (!meta.isTail)
				{
					// keep traversing
					rt_state = RETRANS_1;
				}
			}
		}
		break;
	case RETRANS_2:
		// Retransmit everything until reach tail
		if (!metaRspFifo.empty())
		{
			metaRspFifo.read(meta);
			rt_state = MAIN;
			if (meta.valid)
			{
				ap_uint<24> left = update.latest_acked_req - meta.psn;
				ap_uint<24> known = ptrMeta.acked - meta.psn;
				bool behind = bounded && left[23] == 1;
				// telconic: not what the other side has already
				bool skip = ptrMeta.ackedValid && known[23] == 0 && meta.opCode != RC_RDMA_READ_REQUEST;
				if (!meta.isTail && !behind)
				{
					// keep retransmitting
					metaReqFifo.write(retransMetaReq(meta.next));
					rt_state = RETRANS_2;
				}
				if (!behind && !skip)
				{
					std::cout << std::hex << "[PROCESS RETRANSMISSION " << INSTID << "]: retransmitting psn " << meta.psn << std::endl;
					retrans2event.write(retransEvent(meta.opCode, retrans.qpn, meta.localAddr, meta.remoteAddr, meta.length, meta.psn, meta.lst, meta.offs, meta.imm));
				}
			}
		}
		break;
	case TIMER_RETRANS_0:
		if (!pointerRspFifo.empty())
		{
			std::cout << std::hex << "[PROCESS RETRANSMISSION " << INSTID << "]: timed out, retransmitting qpn " << retrans.qpn << std::endl;
			pointerRspFifo.read(ptrMeta);
			if (ptrMeta.valid)
			{
				// Get continuous stream of meta entries
				metaReqFifo.write(retransMetaReq(ptrMeta.head));
				rt_state = RETRANS_2;
			}
			else
			{
				rt_state = MAIN;
			}
		}
		break;
	} // switch
}

template <int INSTID = 0>
void freelist_handler(	stream<ap_uint<16> >& rt_releaseFifo,
						stream<ap_uint<16> >& rt_freeListFifo)
{
#pragma HLS PIPELINE II=1
#pragma HLS INLINE off

	static ap_uint<16> freeListCounter = 0;
	#pragma HLS reset variable=freeListCounter

	if (!rt_releaseFifo.empty())
	{
		rt_freeListFifo.write(rt_releaseFifo.read());
	}
	// for initialistion to load all pointers into the FIFO
	else if (freeListCounter < META_TABLE_SIZE && !rt_freeListFifo.full())
	{
		rt_freeListFifo.write(freeListCounter);
		freeListCounter++;
	}
}

template <int INSTID = 0>
void retransmitter(	
	stream<retransUpdate>&	rx2retrans_upd,
    stream<retransRdInit>&  retrans2rx_init,
	stream<retransmission>& rx2retrans_req,
	stream<retransmission>& timer2retrans_req,
	stream<retransEntry>&	tx2retrans_insertRequest,
	stream<retransEvent>&	retrans2event,
	stream<ackMeta>&		retrans2ack,
	stream<rxTimerUpdate>&	rxClearTimer_req
) {
//#pragma HLS DATAFLOW
//#pragma HLS INTERFACE ap_ctrl_none register port=return
#pragma HLS INLINE

	static stream<pointerReq>				rt_pointerReqFifo("rt_pointerReqFifo");
	static stream<pointerUpdate>			rt_pointerUpdFifo("rt_pointerUpdFifo");
	static stream<retransPointerEntry> 		rt_pointerRspFifo("rt_pointerRspFifo"); //TODO reorder
	#pragma HLS STREAM depth=2 variable=rt_pointerReqFifo
	#pragma HLS STREAM depth=2 variable=rt_pointerUpdFifo
	#pragma HLS STREAM depth=2 variable=rt_pointerRspFifo

	static stream<retransMetaReq>				rt_metaReqFifo("rt_metaReqFifo");
	static stream<retransMetaEntry>			rt_metaRspFifo("rt_metaRspFifo");
	#pragma HLS STREAM depth=2 variable=rt_metaReqFifo
	#pragma HLS STREAM depth=2 variable=rt_metaRspFifo

	static stream<ap_uint<16> > rt_freeListFifo("rt_freeListFifo");
	#pragma HLS STREAM depth=META_TABLE_SIZE variable=rt_freeListFifo
	static stream<ap_uint<16> > rt_releaseFifo("rt_releaseFifo");
	#pragma HLS STREAM depth=2 variable=rt_releaseFifo

	freelist_handler<INSTID>(rt_releaseFifo, rt_freeListFifo);

	retrans_pointer_table<INSTID>(rt_pointerReqFifo, rt_pointerUpdFifo, rt_pointerRspFifo);

	retrans_meta_table<INSTID>( rt_metaReqFifo,
						rt_metaRspFifo);

	process_retransmissions<INSTID>(
		rx2retrans_upd,
        retrans2rx_init,
		rx2retrans_req,
		timer2retrans_req,
		tx2retrans_insertRequest,
		rt_pointerReqFifo,
		rt_pointerUpdFifo,
		rt_pointerRspFifo,
		rt_metaReqFifo,
		rt_metaRspFifo,
		rt_freeListFifo,
		rt_releaseFifo,
		retrans2event,
		retrans2ack,
		rxClearTimer_req
	);
}
