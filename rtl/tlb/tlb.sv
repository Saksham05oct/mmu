/*
 * Copyright 2023 BSC*
 * *Barcelona Supercomputing Center (BSC)
 * 
 * SPDX-License-Identifier: Apache-2.0 WITH SHL-2.1
 * 
 * Licensed under the Solderpad Hardware License v 2.1 (the “License”); you
 * may not use this file except in compliance with the License, or, at your
 * option, the Apache License version 2.0. You may obtain a copy of the
 * License at
 * 
 * https://solderpad.org/licenses/SHL-2.1/
 * 
 * Unless required by applicable law or agreed to in writing, any work
 * distributed under the License is distributed on an “AS IS” BASIS, WITHOUT
 * WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied. See the
 * License for the specific language governing permissions and limitations
 * under the License.
 */

/* TLB follows SV39 specification*/

module tlb 
import mmu_pkg::*;
#(
)(
    input logic clk_i,                          // System clock signal.
    input logic rstn_i,                         // System reset signal (active low).

    // TLB request-response
    input cache_tlb_comm_t cache_tlb_comm_i,    // Communication from translation requester to TLB.
    output tlb_cache_comm_t tlb_cache_comm_o,   // Communication from TLB to translation requester.

    // PTW request-response
    input ptw_tlb_comm_t ptw_tlb_comm_i,        // Communication from TLB to PTW.
    output tlb_ptw_comm_t tlb_ptw_comm_o,       // Communication from to PTW to TLB.

    // PMU counter events
    output logic pmu_tlb_access_o,              // Accepted Translation request to TLB. 
    output logic pmu_tlb_miss_o                 // Accepted Translation request to TLB misses. 
);

tlb_entry_t [TLB_ENTRIES-1:0] tlb_entries;

logic is_virtualized_env, vs_enable, g_enable;

// Truncate function
function [TLB_IDX_SIZE-1:0] trunc_tlb_idx_size(input [31:0] val_in);
    trunc_tlb_idx_size = val_in[TLB_IDX_SIZE-1:0];
endfunction

function [TLB_IDX_SIZE-1:0] trunc_tlb_idx_size_4in(input [3:0] val_in);
    trunc_tlb_idx_size_4in = val_in[TLB_IDX_SIZE-1:0];
endfunction

// TLB WRITE LOGIC
///////////////////////////////

logic clear_tlb, write_tlb;
logic [TLB_ENTRIES-1:0] clear_mask;
logic [TLB_IDX_SIZE-1:0] write_idx;
tlb_req_tmp_storage_t tlb_req_tmp;

// Sources of the G-stage fields (perms, access, dirty) and the VS-stage fields
// (virt_*). With hgatp=Bare (VS stage only) the PTW returns the VS leaf in
// resp.pte and no guest_pte: the VS fields come from resp.pte and the absent
// G stage is the identity (all permissions, A=D=1).
logic vs_only_fill;
pte_t g_fill_pte, vs_fill_pte;
assign vs_only_fill = tlb_req_tmp.vs_enable & ~tlb_req_tmp.g_enable;
always_comb begin
    vs_fill_pte = vs_only_fill ? ptw_tlb_comm_i.resp.pte : ptw_tlb_comm_i.resp.guest_pte;
    g_fill_pte  = ptw_tlb_comm_i.resp.pte;
    if (vs_only_fill) begin
        g_fill_pte.r = 1'b1; g_fill_pte.w = 1'b1; g_fill_pte.x = 1'b1; g_fill_pte.u = 1'b1;
        g_fill_pte.a = 1'b1; g_fill_pte.d = 1'b1; g_fill_pte.v = 1'b1;
    end
end

logic two_stage_napot;
assign two_stage_napot = tlb_req_tmp.vs_enable & tlb_req_tmp.g_enable & ptw_tlb_comm_i.resp.pte.n;
assign write_idx = tlb_req_tmp.write_idx; // stored write_idx with the eviction idx (calculated in the first cycle of the req)
always_ff @(posedge clk_i, negedge rstn_i) begin
    if(~rstn_i) begin
        for (int i=0; i<TLB_ENTRIES; ++i) begin
            tlb_entries[i] <= '0;
        end
    end else begin
        if (clear_tlb) begin
            for (int i=0; i<TLB_ENTRIES; ++i) begin
                if (clear_mask[i]) tlb_entries[i] <= '0;
            end
        end else if (write_tlb) begin
            tlb_entries[write_idx].vpn <= tlb_req_tmp.vpn;
            tlb_entries[write_idx].asid <= tlb_req_tmp.asid;
            tlb_entries[write_idx].vmid <= tlb_req_tmp.vmid;
            // A G-stage NAPOT leaf under a two-stage entry: the entry maps one 4 KiB
            // page (the VS page may be smaller than 64 KiB), so store that page's
            // PPN, whose low bits are the GPA's, and drop the NAPOT flag.
            tlb_entries[write_idx].ppn <= (two_stage_napot) ? {ptw_tlb_comm_i.resp.pte.ppn[PPN_SIZE-1:NAPOT_BITS], ptw_tlb_comm_i.resp.guest_pte.ppn[NAPOT_BITS-1:0]}
                                                            : ptw_tlb_comm_i.resp.pte.ppn;
            tlb_entries[write_idx].level <= ptw_tlb_comm_i.resp.level;
            tlb_entries[write_idx].dirty <= g_fill_pte.d;
            tlb_entries[write_idx].access <= g_fill_pte.a;
            tlb_entries[write_idx].perms.ur <= g_fill_pte.r & g_fill_pte.u & g_fill_pte.v; // this is slightly different
            tlb_entries[write_idx].perms.uw <= g_fill_pte.w & g_fill_pte.u & g_fill_pte.v;
            tlb_entries[write_idx].perms.ux <= g_fill_pte.x & g_fill_pte.u & g_fill_pte.v;
            tlb_entries[write_idx].perms.sr <= g_fill_pte.r & !g_fill_pte.u & g_fill_pte.v;
            tlb_entries[write_idx].perms.sw <= g_fill_pte.w & !g_fill_pte.u & g_fill_pte.v;
            tlb_entries[write_idx].perms.sx <= g_fill_pte.x & !g_fill_pte.u & g_fill_pte.v;
            tlb_entries[write_idx].valid <= !ptw_tlb_comm_i.resp.error;
            tlb_entries[write_idx].access_fault <= ptw_tlb_comm_i.resp.access_fault;
            tlb_entries[write_idx].g_stage_error <= ptw_tlb_comm_i.resp.g_stage_error;
            tlb_entries[write_idx].vs_leaf <= ptw_tlb_comm_i.resp.vs_leaf;
            tlb_entries[write_idx].guest_pte_off <= ptw_tlb_comm_i.resp.guest_pte_off;
            tlb_entries[write_idx].nempty <= 1'b1;
            tlb_entries[write_idx].pbmt <= ptw_tlb_comm_i.resp.pte.pbmt;
            tlb_entries[write_idx].napot <= ptw_tlb_comm_i.resp.pte.n & ~two_stage_napot;
            // Tag the entry with the translation mode of the request that missed,
            // not the current one: the mode can change while the walk is in flight.
            tlb_entries[write_idx].g_enable <= tlb_req_tmp.g_enable;
            tlb_entries[write_idx].vs_enable <= tlb_req_tmp.vs_enable;
            tlb_entries[write_idx].guest_ppn <= ptw_tlb_comm_i.resp.guest_pte.ppn;
            tlb_entries[write_idx].virt_level <= ptw_tlb_comm_i.resp.virt_level;
            tlb_entries[write_idx].virt_dirty <= vs_fill_pte.d;
            tlb_entries[write_idx].virt_access <= vs_fill_pte.a;
            tlb_entries[write_idx].virt_perms.ur <= vs_fill_pte.r & vs_fill_pte.u & vs_fill_pte.v;
            tlb_entries[write_idx].virt_perms.uw <= vs_fill_pte.w & vs_fill_pte.u & vs_fill_pte.v;
            tlb_entries[write_idx].virt_perms.ux <= vs_fill_pte.x & vs_fill_pte.u & vs_fill_pte.v;
            tlb_entries[write_idx].virt_perms.sr <= vs_fill_pte.r & !vs_fill_pte.u & vs_fill_pte.v;
            tlb_entries[write_idx].virt_perms.sw <= vs_fill_pte.w & !vs_fill_pte.u & vs_fill_pte.v;
            tlb_entries[write_idx].virt_perms.sx <= vs_fill_pte.x & !vs_fill_pte.u & vs_fill_pte.v;
        end
    end
end

// CAM, TLB READ LOGIC
///////////////////////////////

logic [TLB_ENTRIES-1:0] hits_cam;
logic hit_cam;
logic [TLB_IDX_SIZE-1:0] hit_idx;

logic [VPN_MAX_SIZE:0] cache_vpn;
assign cache_vpn = cache_tlb_comm_i.req.vpn;
logic [ASID_SIZE-1:0] cache_asid;
assign cache_asid = cache_tlb_comm_i.req.asid;
logic [ASID_SIZE-2-1:0] cache_vmid;
assign cache_vmid = cache_tlb_comm_i.req.vmid;

// Page size an entry covers. A two-stage entry maps the intersection of its
// VS-stage page (virt_level) and its G-stage page (level), i.e. the smaller of
// the two; KILO_PAGE has the largest encoding. Using the G-stage size alone let
// one 4 KiB VS page hit for every VS page inside the same G-stage superpage.
function automatic logic [1:0] entry_level(input tlb_entry_t e);
    if (e.vs_enable && e.g_enable && (e.virt_level > e.level)) return e.virt_level;
    return e.level;
endfunction

// VPN bits below the entry's page size: they are not compared on a lookup and
// they are taken from the request when forming the PPN.
function automatic logic [VPN_MAX_SIZE-1:0] entry_offset_mask(input tlb_entry_t e);
    case (entry_level(e))
        GIGA_PAGE: return VPN_MAX_SIZE'((1 << (2*PAGE_LVL_BITS)) - 1);
        MEGA_PAGE: return VPN_MAX_SIZE'((1 << PAGE_LVL_BITS) - 1);
        KILO_PAGE: return e.napot ? VPN_MAX_SIZE'((1 << NAPOT_BITS) - 1) : '0;
        default:   return '0;
    endcase
endfunction

// VPN bits a request carries: a G-stage-only request translates a GPA (Sv39x4,
// two more bits), every other request a Sv39 VA.
logic [VPN_MAX_SIZE-1:0] vpn_cmp_mask;
assign vpn_cmp_mask = (is_virtualized_env & g_enable & ~vs_enable) ? '1 : VPN_MAX_SIZE'({VPN_SIZE{1'b1}});

always_comb begin
    for (int i = 0; i < TLB_ENTRIES; i++) begin
        automatic logic mode_ok, id_ok, vpn_ok;
        if (is_virtualized_env) begin
            mode_ok = (tlb_entries[i].vs_enable == vs_enable) && (tlb_entries[i].g_enable == g_enable);
            // VMID tags guest entries. VS-stage translations are also per guest
            // address space, so they match vsatp.ASID as well (G-stage-only
            // entries have no ASID).
            id_ok   = (tlb_entries[i].vmid == cache_vmid) && (!vs_enable || (tlb_entries[i].asid == cache_asid));
        end else begin
            mode_ok = !(tlb_entries[i].vs_enable || tlb_entries[i].g_enable);
            id_ok   = (tlb_entries[i].asid == cache_asid);
        end
        vpn_ok = ((tlb_entries[i].vpn ^ cache_vpn[VPN_MAX_SIZE-1:0]) & vpn_cmp_mask & ~entry_offset_mask(tlb_entries[i])) == '0;
        hits_cam[i] = mode_ok && id_ok && vpn_ok && tlb_entries[i].nempty;
    end
end
assign hit_cam = |hits_cam;

// encodes the hit index
logic found;
always_comb begin
    hit_idx = '0; // don't care if no 'in' bits set
    found = 0;
    for (int i = 0; (i < TLB_ENTRIES) && (!found); i++) begin
        if (hits_cam[i]==1'b1) begin
            hit_idx = trunc_tlb_idx_size($unsigned(i));
            found = 1;
        end
    end
end

// HIT LOGIC
///////////////////////////////

logic tlb_hit, tlb_miss, store_hit, vm_enable, tlb_entry_access_is_zero, tlb_entry_dirty_is_zero, passthrough;

logic read_ok, write_ok, exec_ok, sv_priv_lvl; // value chagned by permission checking logic
logic virt_read_ok, virt_write_ok, virt_exec_ok;

assign vm_enable = cache_tlb_comm_i.vm_enable;
assign vs_enable = cache_tlb_comm_i.vs_enable;
assign g_enable  = cache_tlb_comm_i.g_enable;
assign is_virtualized_env = vs_enable | g_enable;
assign passthrough = cache_tlb_comm_i.req.passthrough;

assign tlb_entry_access_is_zero = hit_cam && ((tlb_entries[hit_idx].vs_enable == vs_enable) && (tlb_entries[hit_idx].g_enable == g_enable)) ? !tlb_entries[hit_idx].access && tlb_entries[hit_idx].valid : '0;
assign tlb_entry_dirty_is_zero = hit_cam && ((tlb_entries[hit_idx].vs_enable == vs_enable) && (tlb_entries[hit_idx].g_enable == g_enable)) ? !store_hit && tlb_entries[hit_idx].valid : '0;

assign tlb_hit = vm_enable && hit_cam && store_hit;
assign tlb_miss = vm_enable && !(hit_cam);

// This logic solves the problem of a store hitting in TLB a page not marked as dirty
always_comb begin
    if (cache_tlb_comm_i.req.store) begin
        if(tlb_entries[hit_idx].dirty) begin // dirty page, no problem
            store_hit = 1'b1;
        end else if (!write_ok || !tlb_entries[hit_idx].valid) begin // no write perms OR PTW error entry -> hit to raise STORE xcpt
            store_hit = 1'b1;
        end else begin // we have the right permissions, but the page is not set as dirty, we have to mark it as so in the PT
            store_hit = 1'b0;
        end
    end else begin // not a store, no problem
        store_hit = 1'b1;
    end
end

// EVICTION MECHANISM
///////////////////////////////
logic has_invalid_entry, access_hit;
logic unsigned [TLB_IDX_SIZE-1:0] eviction_idx, invalid_idx, plru_eviction_idx;

assign access_hit = tlb_hit & cache_tlb_comm_i.req.valid;

pseudoLRU #(.ENTRIES(TLB_ENTRIES)) tlb_PLRU (
    .clk_i(clk_i),
    .rstn_i(rstn_i),
    .access_hit_i(access_hit),
    .access_idx_i(hit_idx),
    .replacement_idx_o(plru_eviction_idx)
);

// Detect and identify if and entry is not being used
always_comb begin
    invalid_idx = '0;
    has_invalid_entry = ~tlb_entries[invalid_idx].nempty;
    while (!has_invalid_entry && (invalid_idx != trunc_tlb_idx_size(TLB_ENTRIES-1))) begin
        invalid_idx = trunc_tlb_idx_size_4in(invalid_idx + 1'b1);
        has_invalid_entry = ~tlb_entries[invalid_idx].nempty;
    end
end

assign eviction_idx = has_invalid_entry ? invalid_idx : plru_eviction_idx;

// FLUSH LOGIC
///////////////////////////////

logic clean_tlb; // TLB FSM changes this value

always_comb begin
    clear_tlb = 1'b0;
    clear_mask = '0;
    if (ptw_tlb_comm_i.invalidate_tlb) begin 
        clear_tlb = 1'b1;
        clear_mask = 'hFF;
    end else if (ptw_tlb_comm_i.invalidate_tlb_satp) begin 
        clear_tlb = 1'b1;
        for (int i=0; i<TLB_ENTRIES; ++i) begin
            if ((tlb_entries[i].valid && !tlb_entries[i].vs_enable && !tlb_entries[i].g_enable)) begin
                clear_mask[i] = 1'b1; // invalidate the hypervisor level TLB entries
            end 
        end
    end else if (ptw_tlb_comm_i.invalidate_tlb_vsatp) begin 
        clear_tlb = 1'b1;
        for (int i=0; i<TLB_ENTRIES; ++i) begin
            if ((tlb_entries[i].valid && tlb_entries[i].vs_enable)) begin
                clear_mask[i] = 1'b1; // invalidate the guest level TLB entries
            end 
        end
    end else if (ptw_tlb_comm_i.invalidate_tlb_hgatp) begin 
        clear_tlb = 1'b1;
        for (int i=0; i<TLB_ENTRIES; ++i) begin
            if ((tlb_entries[i].valid && tlb_entries[i].g_enable)) begin
                clear_mask[i] = 1'b1; // invalidate the guest level TLB entries
            end 
        end
    end else if (clean_tlb) begin // flush invalid entries and cam hit in a non-dirty page when store arrives
        clear_tlb = 1'b1;
        for (int i=0; i<TLB_ENTRIES; ++i) begin
            if (!tlb_entries[i].valid || ((trunc_tlb_idx_size($unsigned(i)) == hit_idx) && hit_cam && !store_hit)) begin
                clear_mask[i] = 1'b1; // invalidate the TLB entry because we do not have dirty bit on it and is required or entry is invalid
            end 
        end
    end
end

// TLB FSM, in case of TLB miss 
///////////////////////////////

typedef enum logic [1:0] {
    IDLE,
    SEND_REQUEST,
    WAIT_RESPONSE,
    INVALIDATED_WAIT_RESPONSE
} ptw_state;

ptw_state current_state, next_state;
logic store_tlb_req, send_tlb_req, tlb_ready;
logic pmu_tlb_access, pmu_tlb_miss;

always_comb begin
    store_tlb_req = 1'b0;
    send_tlb_req = 1'b0;
    write_tlb = 1'b0;
    clean_tlb = 1'b0;
    tlb_ready = 1'b0;
    pmu_tlb_access = 1'b0;
    pmu_tlb_miss = 1'b0;
    next_state = current_state; // By default, we remain in the same state
    case (current_state)
        IDLE : begin
            tlb_ready = 1'b1;
            if (cache_tlb_comm_i.req.valid) begin // if we have a valid request always try to clean the tlb
                clean_tlb = 1'b1; // flush invalid pages, and not dirty page case
                pmu_tlb_access = 1'b1; // tlb access event for PMU
                if (tlb_miss) begin 
                    store_tlb_req = 1'b1; // store req to send it in the next state
                    pmu_tlb_miss = 1'b1; // tlb miss event for PMU
                    next_state = SEND_REQUEST;
                end
            end 
        end
        SEND_REQUEST : begin
            send_tlb_req = 1'b1; // send stored request to PTW
            if (!ptw_tlb_comm_i.ptw_ready && (ptw_tlb_comm_i.invalidate_tlb || ptw_tlb_comm_i.invalidate_tlb_satp || ptw_tlb_comm_i.invalidate_tlb_vsatp || ptw_tlb_comm_i.invalidate_tlb_hgatp)) begin
                next_state = IDLE; // TLB request cancelled
            end else if (ptw_tlb_comm_i.ptw_ready) begin
                if (ptw_tlb_comm_i.invalidate_tlb || ptw_tlb_comm_i.invalidate_tlb_satp || ptw_tlb_comm_i.invalidate_tlb_vsatp || ptw_tlb_comm_i.invalidate_tlb_hgatp) begin
                    next_state = INVALIDATED_WAIT_RESPONSE; 
                end else begin
                    next_state = WAIT_RESPONSE;    // go to waiting for response state
                end
            end 
        end
        WAIT_RESPONSE : begin
            if (ptw_tlb_comm_i.resp.valid) begin
                write_tlb = 1'b1;
                next_state = IDLE;
            end else if (ptw_tlb_comm_i.invalidate_tlb || ptw_tlb_comm_i.invalidate_tlb_satp || ptw_tlb_comm_i.invalidate_tlb_vsatp || ptw_tlb_comm_i.invalidate_tlb_hgatp) begin
                next_state = INVALIDATED_WAIT_RESPONSE; 
            end
        end
        INVALIDATED_WAIT_RESPONSE : begin
            if (ptw_tlb_comm_i.resp.valid) begin
                next_state = IDLE;   // we catched the request in progress
            end
        end
    endcase
end

always_ff @(posedge clk_i, negedge rstn_i) begin
    if (!rstn_i) begin
        current_state <= IDLE;
    end else begin
        current_state <= next_state;
    end
end

always_ff @(posedge clk_i, negedge rstn_i) begin
    if (!rstn_i) begin
        tlb_req_tmp <= '0;
    end else if (store_tlb_req) begin
        tlb_req_tmp.vpn <= cache_tlb_comm_i.req.vpn[VPN_MAX_SIZE-1:0];
        tlb_req_tmp.asid <= cache_tlb_comm_i.req.asid;
        tlb_req_tmp.vmid <= cache_tlb_comm_i.req.vmid;
        tlb_req_tmp.store <= cache_tlb_comm_i.req.store;
        tlb_req_tmp.fetch <= cache_tlb_comm_i.req.instruction;
        tlb_req_tmp.prv <= cache_tlb_comm_i.priv_lvl;
        tlb_req_tmp.vs_enable <= vs_enable;
        tlb_req_tmp.g_enable <= g_enable;
        tlb_req_tmp.write_idx <= eviction_idx;
    end
end

// TLB-PTW send request
always_comb begin
    if (send_tlb_req) begin
        tlb_ptw_comm_o.req.valid = 1'b1;
        tlb_ptw_comm_o.req.vpn = tlb_req_tmp.vpn;
        tlb_ptw_comm_o.req.asid = tlb_req_tmp.asid;
        tlb_ptw_comm_o.req.vmid = tlb_req_tmp.vmid;
        tlb_ptw_comm_o.req.prv = tlb_req_tmp.prv;
        tlb_ptw_comm_o.req.store = tlb_req_tmp.store;
        tlb_ptw_comm_o.req.fetch = tlb_req_tmp.fetch;
        tlb_ptw_comm_o.req.en_vs = tlb_req_tmp.vs_enable;
        tlb_ptw_comm_o.req.en_g  = tlb_req_tmp.g_enable;
    end else begin
        tlb_ptw_comm_o.req = '0;
    end
end




// PERMISSION CHECKING
///////////////////////////////

assign sv_priv_lvl = (cache_tlb_comm_i.priv_lvl != '0) ? 1'b1 : 1'b0; // if we are not user -> supervisor

// Read permission
always_comb begin
    if (sv_priv_lvl & ~is_virtualized_env) begin // Virtualized force to user mode
        if (ptw_tlb_comm_i.ptw_mstatus.sum) begin // if SUM bit is set, in SV we can read in readable user pages
            if (ptw_tlb_comm_i.ptw_mstatus.mxr) begin // if MXR bit is set, executable pages can be also readed
                read_ok = tlb_entries[hit_idx].perms.sr | tlb_entries[hit_idx].perms.ur | tlb_entries[hit_idx].perms.sx | tlb_entries[hit_idx].perms.ux;
            end else begin
                read_ok = tlb_entries[hit_idx].perms.sr | tlb_entries[hit_idx].perms.ur;
            end
        end else begin
            if (ptw_tlb_comm_i.ptw_mstatus.mxr) begin // if MXR bit is set, executable pages can be also readed
                read_ok = tlb_entries[hit_idx].perms.sr | tlb_entries[hit_idx].perms.sx;
            end else begin
                read_ok = tlb_entries[hit_idx].perms.sr;
            end
        end
    end else begin // User mode
        if (ptw_tlb_comm_i.ptw_mstatus.mxr) begin // if MXR bit is set, executable pages can be also readed
            read_ok = tlb_entries[hit_idx].perms.ur | tlb_entries[hit_idx].perms.ux;
        end else begin
            read_ok = tlb_entries[hit_idx].perms.ur;
        end
    end
end

// Virtual read permission
always_comb begin
  if (sv_priv_lvl) begin
      if (ptw_tlb_comm_i.ptw_vsstatus.sum) begin // if SUM bit is set, in SV we can read in readable user pages
          if (ptw_tlb_comm_i.ptw_mstatus.mxr || ptw_tlb_comm_i.ptw_vsstatus.mxr) begin // if MXR bit is set, executable pages can be also readed
              virt_read_ok = tlb_entries[hit_idx].virt_perms.sr | tlb_entries[hit_idx].virt_perms.ur | tlb_entries[hit_idx].virt_perms.sx | tlb_entries[hit_idx].virt_perms.ux;
          end else begin
              virt_read_ok = tlb_entries[hit_idx].virt_perms.sr | tlb_entries[hit_idx].virt_perms.ur;
          end
      end else begin
          if (ptw_tlb_comm_i.ptw_mstatus.mxr || ptw_tlb_comm_i.ptw_vsstatus.mxr) begin // if MXR bit is set, executable pages can be also readed
              virt_read_ok = tlb_entries[hit_idx].virt_perms.sr | tlb_entries[hit_idx].virt_perms.sx;
          end else begin
              virt_read_ok = tlb_entries[hit_idx].virt_perms.sr;
          end
      end
  end else begin // User mode
      if (ptw_tlb_comm_i.ptw_mstatus.mxr || ptw_tlb_comm_i.ptw_vsstatus.mxr) begin // if MXR bit is set, executable pages can be also readed
          virt_read_ok = tlb_entries[hit_idx].virt_perms.ur | tlb_entries[hit_idx].virt_perms.ux;
      end else begin
          virt_read_ok = tlb_entries[hit_idx].virt_perms.ur;
      end
  end
end

// Write permission
always_comb begin
    if(sv_priv_lvl & ~is_virtualized_env) begin // Virtualized force to user mode
        if (ptw_tlb_comm_i.ptw_mstatus.sum) begin // if SUM bit is set, in SV we can write in writable user pages
            write_ok = tlb_entries[hit_idx].perms.sw | tlb_entries[hit_idx].perms.uw;
        end else begin
            write_ok = tlb_entries[hit_idx].perms.sw;
        end
    end else begin
        write_ok = tlb_entries[hit_idx].perms.uw;
    end
end

// Virtual write permission
always_comb begin
  if(sv_priv_lvl) begin
      if (ptw_tlb_comm_i.ptw_vsstatus.sum) begin // if SUM bit is set, in SV we can write in writable user pages
          virt_write_ok = tlb_entries[hit_idx].virt_perms.sw | tlb_entries[hit_idx].virt_perms.uw;
      end else begin
          virt_write_ok = tlb_entries[hit_idx].virt_perms.sw;
      end
  end else begin
      virt_write_ok = tlb_entries[hit_idx].virt_perms.uw;
  end
end

// Execution permission
assign exec_ok = (sv_priv_lvl & ~is_virtualized_env) ? tlb_entries[hit_idx].perms.sx : tlb_entries[hit_idx].perms.ux;

// Virtual execution permission
// A data request that checks execute permission (HLVX) is a load for SUM:
// with vsstatus.SUM set, VS mode may also use user-executable pages.
// Instruction fetches from VS mode never may.
assign virt_exec_ok = (sv_priv_lvl) ? (tlb_entries[hit_idx].virt_perms.sx |
                                       (~cache_tlb_comm_i.req.instruction & ptw_tlb_comm_i.ptw_vsstatus.sum & tlb_entries[hit_idx].virt_perms.ux))
                                    : tlb_entries[hit_idx].virt_perms.ux;

// VS-stage page faults, for entries with the VS stage enabled (also when
// hgatp=Bare; a G-stage-only entry has no VS stage to fault in).
//  - The walk failed in the VS stage.
//  - The VS leaf denies the access or has A=0 (or D=0 for a store). This is
//    checked on hit_cam, not tlb_hit, so a G-stage D=0 cannot hide it, and also
//    when the G-stage translation of the leaf's GPA failed: the VS-stage fault
//    comes first. It is skipped only when the G stage failed before the VS leaf
//    was reached (on a VS page-table read), when virt_* hold no leaf.
logic vs_entry, vs_leaf_known, vs_walk_error;
assign vs_entry      = tlb_entries[hit_idx].vs_enable;
assign vs_leaf_known = vs_entry && (tlb_entries[hit_idx].valid || (tlb_entries[hit_idx].g_stage_error && tlb_entries[hit_idx].vs_leaf));
assign vs_walk_error = vs_entry && hit_cam && !tlb_entries[hit_idx].valid && !tlb_entries[hit_idx].g_stage_error;

logic vs_leaf_xcpt_if, vs_leaf_xcpt_st, vs_leaf_xcpt_ld;
assign vs_leaf_xcpt_if = vs_leaf_known && hit_cam && (!virt_exec_ok || !tlb_entries[hit_idx].virt_access);
assign vs_leaf_xcpt_st = vs_leaf_known && hit_cam && (!virt_write_ok || !tlb_entries[hit_idx].virt_access || !tlb_entries[hit_idx].virt_dirty);
assign vs_leaf_xcpt_ld = vs_leaf_known && hit_cam && (!virt_read_ok || !tlb_entries[hit_idx].virt_access);

logic vs_xcpt_if, vs_xcpt_st, vs_xcpt_ld;
assign vs_xcpt_if = vs_walk_error || vs_leaf_xcpt_if;
assign vs_xcpt_st = vs_walk_error || vs_leaf_xcpt_st;
assign vs_xcpt_ld = vs_walk_error || vs_leaf_xcpt_ld;

// The walk stopped on a page-table read outside mapped memory (sargantana#113
// items 3 and 16). That is an access fault of the original access type, in any
// stage: native, VS-stage, or G-stage (an Sv39x4 table, including the hgatp
// root, for a VS page-table page or for the final GPA, also with vsatp=Bare).
// The PTW flags a G-stage one as g_stage_error too; it must not become a
// guest-page fault. A VS-leaf fault, found before the G-stage walk of the
// leaf's GPA, still comes first (vs_leaf_known covers that walk).
logic af_entry;
assign af_entry = vm_enable && hit_cam && !tlb_entries[hit_idx].valid && tlb_entries[hit_idx].access_fault;

logic native_entry;
assign native_entry = ~(tlb_entries[hit_idx].vs_enable || tlb_entries[hit_idx].g_enable);

logic xcpt_if, xcpt_st, xcpt_ld;
assign xcpt_if = vm_enable && ((native_entry && ((tlb_hit && (!exec_ok || !tlb_entries[hit_idx].valid)) || tlb_entry_access_is_zero)) || vs_xcpt_if || af_entry);
assign xcpt_st = vm_enable && ((native_entry && ((tlb_hit && (!write_ok || !tlb_entries[hit_idx].valid)) || tlb_entry_access_is_zero || tlb_entry_dirty_is_zero)) || vs_xcpt_st || af_entry);
assign xcpt_ld = vm_enable && ((native_entry && ((tlb_hit && (!read_ok || !tlb_entries[hit_idx].valid)) || tlb_entry_access_is_zero)) || vs_xcpt_ld || af_entry);

// G-stage (guest-page) faults, only when there is no VS-stage fault.
logic guest_xcpt_if, guest_xcpt_st, guest_xcpt_ld;
assign guest_xcpt_if = vm_enable && tlb_entries[hit_idx].g_enable && !vs_xcpt_if && !af_entry &&
                       ((tlb_hit && !exec_ok) || (hit_cam && tlb_entries[hit_idx].g_stage_error) || tlb_entry_access_is_zero);
assign guest_xcpt_st = vm_enable && tlb_entries[hit_idx].g_enable && !vs_xcpt_st && !af_entry &&
                       ((tlb_hit && !write_ok) || (hit_cam && tlb_entries[hit_idx].g_stage_error) || tlb_entry_access_is_zero || tlb_entry_dirty_is_zero);
assign guest_xcpt_ld = vm_enable && tlb_entries[hit_idx].g_enable && !vs_xcpt_ld && !af_entry &&
                       ((tlb_hit && !read_ok) || (hit_cam && tlb_entries[hit_idx].g_stage_error) || tlb_entry_access_is_zero);

// PPN ASSIGNAMENT
///////////////////////////////

logic [PPN_SIZE-1:0] resp_ppn, guest_ppn, hit_offset_mask;

// The PTW returns superpages as the PPN of the accessed 4 KiB page. Everything
// below the entry's page size comes from the request, and all of it is taken
// from the hit entry: mixing in terms gated by "some entry of size X hit"
// merged PPNs when two entries of different sizes matched the same address.
assign hit_offset_mask = PPN_SIZE'(entry_offset_mask(tlb_entries[hit_idx]));

always_comb begin
    if (!(vm_enable & ~passthrough)) begin
        resp_ppn = (tlb_entries[hit_idx].g_enable & ~tlb_entries[hit_idx].vs_enable) ? PPN_SIZE'(cache_vpn)
                                                                                     : PPN_SIZE'(cache_vpn[VPN_SIZE:0]);
    end else if (hit_cam) begin
        resp_ppn = (tlb_entries[hit_idx].ppn & ~hit_offset_mask) | (PPN_SIZE'(cache_vpn) & hit_offset_mask);
    end else begin
        resp_ppn = '0;
    end
end

// Guest physical page, used by the requester for htval/mtval2 on guest-page faults.
always_comb begin
    if (!tlb_entries[hit_idx].g_enable) begin
        guest_ppn = '0;
    end else if (!(vm_enable & ~passthrough)) begin
        guest_ppn = (~tlb_entries[hit_idx].vs_enable) ? PPN_SIZE'(cache_vpn) : PPN_SIZE'(cache_vpn[VPN_SIZE:0]);
    end else if (!hit_cam) begin
        guest_ppn = '0;
    end else if (!tlb_entries[hit_idx].vs_enable) begin
        guest_ppn = PPN_SIZE'(cache_vpn);                    // G-stage only: GPA = VA
    end else if (tlb_entries[hit_idx].g_stage_error) begin
        guest_ppn = tlb_entries[hit_idx].guest_ppn;          // the page the G-stage faulted on
    end else begin
        guest_ppn = (tlb_entries[hit_idx].guest_ppn & ~hit_offset_mask) | (PPN_SIZE'(cache_vpn) & hit_offset_mask);
    end
end

// TLB RESPONSE
///////////////////////////////

assign tlb_cache_comm_o.resp.miss = tlb_miss;
assign tlb_cache_comm_o.resp.ppn = resp_ppn;
assign tlb_cache_comm_o.resp.guest_ppn = guest_ppn;
assign tlb_cache_comm_o.resp.xcpt.load = xcpt_ld;
assign tlb_cache_comm_o.resp.xcpt.store = xcpt_st;
assign tlb_cache_comm_o.resp.xcpt.fetch = xcpt_if;
// Qualifies the xcpt.* above: the walk failed on a page-table read outside
// mapped memory, so the requester must report an access fault, not a page fault.
// Gated on hitting an entry the PTW marked as an access fault, so it can never
// relabel an unrelated page fault (a permission or A/D-bit fault) as an access
// fault, and off when the VS leaf faults for this request first. The request
// type picks the VS-leaf check (an HLVX data request is checked as a load here).
logic vs_leaf_xcpt_req;
assign vs_leaf_xcpt_req = cache_tlb_comm_i.req.instruction ? vs_leaf_xcpt_if :
                          cache_tlb_comm_i.req.store       ? vs_leaf_xcpt_st : vs_leaf_xcpt_ld;
assign tlb_cache_comm_o.resp.access_fault = af_entry & ~vs_leaf_xcpt_req;

assign tlb_cache_comm_o.resp.guest_xcpt.load = guest_xcpt_ld;
assign tlb_cache_comm_o.resp.guest_xcpt.store = guest_xcpt_st;
assign tlb_cache_comm_o.resp.guest_xcpt.fetch = guest_xcpt_if;
// The G-stage fault happened on the implicit read of a VS-stage PTE: guest_ppn
// is that page-table page and guest_pte_off the PTE's offset in it.
logic guest_implicit;
assign guest_implicit = vm_enable & ~passthrough & hit_cam
                      & tlb_entries[hit_idx].g_enable & tlb_entries[hit_idx].vs_enable
                      & tlb_entries[hit_idx].g_stage_error & ~tlb_entries[hit_idx].vs_leaf;
assign tlb_cache_comm_o.resp.guest_implicit = guest_implicit;
assign tlb_cache_comm_o.resp.guest_pte_off = guest_implicit ? tlb_entries[hit_idx].guest_pte_off : 12'b0;
assign tlb_cache_comm_o.resp.pbmt = (vm_enable & hit_cam & ~passthrough) ? tlb_entries[hit_idx].pbmt : 2'b00;

assign tlb_cache_comm_o.tlb_ready = tlb_ready; 

// Index of the CAM entry that matched (meaningful only when the response is a hit).
assign tlb_cache_comm_o.resp.hit_idx = 8'(hit_idx);

// PMU EVENTS
///////////////////////////////
assign pmu_tlb_access_o = pmu_tlb_access;
assign pmu_tlb_miss_o = pmu_tlb_miss;

endmodule
 
