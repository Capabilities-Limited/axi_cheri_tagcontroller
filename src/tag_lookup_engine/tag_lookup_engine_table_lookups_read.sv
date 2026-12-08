module tag_lookup_engine_table_lookups_read #(
  parameter type tag_req_t = logic,
  parameter type leaf_read_resp_t = logic,
  parameter type root_read_resp_t = logic,
  parameter type axi_addr_t = logic,
  parameter int unsigned GROUPING_FACTOR = 256,
  parameter int unsigned BITS_PER_LEAF_FLIT = 4,
  parameter int unsigned MAX_IN_FLIGHT = 4,
  parameter int unsigned ACTIVE_SLOTS = MAX_IN_FLIGHT
) (
  input  logic            clk_i,
  input  logic            rst_ni,
  // incoming interface
  input  logic            req_valid_i,
  output logic            req_ready_o,
  input  tag_req_t        req_i,
  output logic            resp_valid_o,
  input  logic            resp_ready_i,
  output leaf_read_resp_t resp_o,
  // outgoing root interface
  output logic            root_req_valid_o,
  input  logic            root_req_ready_i,
  output tag_req_t        root_req_o,
  input  logic            root_resp_valid_i,
  output logic            root_resp_ready_o,
  input  root_read_resp_t root_resp_i,
  // outgoing leaf interface
  output logic            leaf_req_valid_o,
  input  logic            leaf_req_ready_i,
  output tag_req_t        leaf_req_o,
  output logic            leaf_req_speculative_o,
  input  logic            leaf_resp_valid_i,
  output logic            leaf_resp_ready_o,
  input  leaf_read_resp_t leaf_resp_i,
  // performance events
  output axi_tagctrl_pkg::tag_lookup_engine_table_lookups_read_events_t events_o
);

  localparam int unsigned SlotWidth = cf_math_pkg::idx_width(ACTIVE_SLOTS);
  localparam int unsigned ResultWidth = $clog2(MAX_IN_FLIGHT);
  localparam int unsigned RootShift = $clog2(GROUPING_FACTOR);
  localparam int unsigned LeafShift = $clog2(BITS_PER_LEAF_FLIT);
  localparam int unsigned RootBitWidth = cf_math_pkg::idx_width($bits(root_resp_i.data));
  typedef logic [SlotWidth-1:0] slot_t;
  typedef logic [ResultWidth-1:0] result_idx_t;

  typedef struct packed {
    logic allocated, root_sent, leaf_sent, root_received, leaf_received, retried;
    logic has_leaf;
    axi_pkg::resp_t root_resp;
    logic root_hit, root_last, root_aborted;
    leaf_read_resp_t leaf_status;
    axi_addr_t addr;
    result_idx_t result_idx;
  } work_t;

  typedef struct packed {
    leaf_read_resp_t resp;
    logic root_zero;
  } result_t;

  work_t [ACTIVE_SLOTS-1:0] work_q, work_d, work_issue;
  result_t [MAX_IN_FLIGHT-1:0] result_q;
  logic [MAX_IN_FLIGHT-1:0] reserved_q, complete_q;
  logic [$bits(req_i.a_x_id)-1:0] result_id_q [MAX_IN_FLIGHT];
  result_idx_t head_q, tail_q, completion_idx;
  axi_pkg::len_t flit_q;
  slot_t free_slot, root_slot, leaf_slot, completion_slot;
  slot_t held_root_q, held_leaf_q;
  logic root_hold_q, leaf_hold_q, held_spec_q, held_retry_q;
  logic free_valid, root_selected, leaf_selected, leaf_retry;
  logic allocate, retire, completion_valid, forward_completion;
  logic last_flit;
  axi_addr_t entry_addr;
  result_t completion, head_result;

  function automatic tag_req_t lookup_req(slot_t slot, axi_addr_t addr);
    tag_req_t req = '0;
    req.a_x_id[SlotWidth-1:0] = slot;
    req.a_x_addr = addr;
    req.x_last = 1'b1;
    return req;
  endfunction

  // A root or leaf response with an error (e.g. an uncorrectable ECC error in the tag caches) is
  // final: a root response with an error has no valid "has leaf" information, so no leaf lookup
  // is done and the error is returned, and a leaf response with an error is not retried (a retry
  // could hide the error, e.g. if the line holding the tags was dropped).
  function automatic logic root_ok(root_read_resp_t r);
    return r.resp == axi_pkg::RESP_OKAY;
  endfunction

  function automatic logic leaf_ok(leaf_read_resp_t r);
    return r.resp == axi_pkg::RESP_OKAY;
  endfunction

  function automatic logic needs_retry(work_t w);
    return w.root_received && w.has_leaf && w.leaf_received &&
           !w.leaf_status.hit && leaf_ok(w.leaf_status) && !w.retried;
  endfunction

  function automatic logic finished(work_t w);
    return w.allocated && w.root_received && !needs_retry(w) &&
           (w.leaf_received || (!w.has_leaf && !w.leaf_sent));
  endfunction

  assign last_flit = flit_q == req_i.extra_flits;
  assign entry_addr = flit_q == 0 ? req_i.a_x_addr :
      ((req_i.a_x_addr >> LeafShift) + axi_addr_t'(flit_q)) << LeafShift;
  assign allocate = req_valid_i && free_valid && !reserved_q[tail_q];
  assign req_ready_o = free_valid && !reserved_q[tail_q] && last_flit;
  assign root_resp_ready_o = 1'b1;
  assign leaf_resp_ready_o = 1'b1;

  // Reserve an in-order result position before sending either cache request.
  // A tagged flit can complete out of order and release its work slot.
  always_comb begin
    free_slot = '0;
    free_valid = 1'b0;
    for (int i = 0; i < ACTIVE_SLOTS; i++) begin
      if (!work_q[i].allocated) begin
        free_slot = slot_t'(i);
        free_valid = 1'b1;
        break;
      end
    end
  end

  always_comb begin
    work_issue = work_q;
    if (allocate) begin
      work_issue[free_slot] = '0;
      work_issue[free_slot].allocated = 1'b1;
      work_issue[free_slot].addr = entry_addr;
      work_issue[free_slot].result_idx = tail_q;
    end

    root_slot = held_root_q;
    root_selected = root_hold_q;
    leaf_slot = held_leaf_q;
    leaf_selected = leaf_hold_q;
    leaf_retry = leaf_hold_q && held_retry_q;
    leaf_req_speculative_o = leaf_hold_q && held_spec_q;
    for (int i = 0; i < ACTIVE_SLOTS; i++) begin
      if (!root_selected && work_issue[i].allocated && !work_issue[i].root_sent) begin
        root_slot = slot_t'(i);
        root_selected = 1'b1;
      end
      if (!leaf_selected && work_issue[i].allocated && needs_retry(work_issue[i])) begin
        leaf_slot = slot_t'(i);
        leaf_selected = 1'b1;
        leaf_retry = 1'b1;
      end
    end
    for (int i = 0; i < ACTIVE_SLOTS; i++) begin
      if (!leaf_selected && work_issue[i].allocated && !work_issue[i].leaf_sent &&
          (!work_issue[i].root_received || work_issue[i].has_leaf)) begin
        leaf_slot = slot_t'(i);
        leaf_selected = 1'b1;
        leaf_req_speculative_o = !work_issue[i].root_received;
      end
    end
    root_req_valid_o = root_selected;
    root_req_o = lookup_req(root_slot, work_issue[root_slot].addr >> RootShift);
    leaf_req_valid_o = leaf_selected;
    leaf_req_o = lookup_req(leaf_slot, work_issue[leaf_slot].addr);
  end

  always_comb begin
    completion_valid = 1'b0;
    completion_slot = '0;
    for (int i = 0; i < ACTIVE_SLOTS; i++) begin
      // Prefer a completion that the consumer can take this cycle.
      if (finished(work_q[i]) &&
          !(leaf_hold_q && held_leaf_q == slot_t'(i)) &&
          (!completion_valid || work_q[i].result_idx == head_q)) begin
        completion_slot = slot_t'(i);
        completion_valid = 1'b1;
      end
    end
    completion_idx = work_q[completion_slot].result_idx;
    completion.root_zero = !work_q[completion_slot].has_leaf;
    completion.resp = work_q[completion_slot].leaf_status;
    if (completion.root_zero) begin
      completion.resp = '0;
      completion.resp.resp = work_q[completion_slot].root_resp;
      completion.resp.hit = work_q[completion_slot].root_hit;
      completion.resp.last = work_q[completion_slot].root_last;
      completion.resp.aborted = work_q[completion_slot].root_aborted;
    end
    completion.resp.id = result_id_q[completion_idx];
  end

  always_comb begin
    work_d = work_issue;
    if (root_selected && root_req_ready_i) work_d[root_slot].root_sent = 1'b1;
    if (leaf_selected && leaf_req_ready_i) begin
      work_d[leaf_slot].leaf_sent = 1'b1;
      if (leaf_retry) begin
        work_d[leaf_slot].retried = 1'b1;
        work_d[leaf_slot].leaf_received = 1'b0;
      end
    end
    if (root_resp_valid_i) begin
      automatic slot_t idx = slot_t'(root_resp_i.id);
      automatic logic [RootBitWidth-1:0] bit_idx = RootBitWidth'(work_issue[idx].addr >> RootShift);
      work_d[idx].root_received = 1'b1;
      work_d[idx].has_leaf = root_ok(root_resp_i) && root_resp_i.data[$bits(root_resp_i.data) > 1 ? bit_idx : '0];
      work_d[idx].root_resp = root_resp_i.resp;
      work_d[idx].root_hit = root_resp_i.hit;
      work_d[idx].root_last = root_resp_i.last;
      work_d[idx].root_aborted = root_resp_i.aborted;
    end
    if (leaf_resp_valid_i) begin
      automatic slot_t idx = slot_t'(leaf_resp_i.id);
      work_d[idx].leaf_received = 1'b1;
      work_d[idx].leaf_status = leaf_resp_i;
    end
    if (completion_valid) work_d[completion_slot].allocated = 1'b0;
  end

  assign forward_completion = completion_valid && completion_idx == head_q;
  assign head_result = forward_completion ? completion : result_q[head_q];
  assign resp_valid_o = complete_q[head_q] || forward_completion;
  assign resp_o = head_result.resp;
  assign retire = resp_valid_o && resp_ready_i;

  always_comb begin
    events_o = '0;
    events_o.alloc = allocate;
    events_o.retire_wait = reserved_q[head_q] && !retire;
    for (int i = 0; i < ACTIVE_SLOTS; i++) begin
      if (work_q[i].allocated && work_q[i].result_idx == head_q && !retire) begin
        events_o.retire_wait_root = !work_q[i].root_received;
        events_o.retire_wait_leaf = !work_q[i].root_received ||
                                     (work_q[i].has_leaf && !work_q[i].leaf_received);
      end
    end
    events_o.retire_tags_zero = retire && resp_o.data == '0;
    events_o.retire_root_zero = retire && head_result.root_zero;
  end

  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      work_q <= '0;
      reserved_q <= '0;
      complete_q <= '0;
      head_q <= '0;
      tail_q <= '0;
      flit_q <= '0;
      root_hold_q <= 1'b0;
      leaf_hold_q <= 1'b0;
      held_root_q <= '0;
      held_leaf_q <= '0;
      held_spec_q <= 1'b0;
      held_retry_q <= 1'b0;
    end else begin
      work_q <= work_d;
      root_hold_q <= root_selected && !root_req_ready_i;
      leaf_hold_q <= leaf_selected && !leaf_req_ready_i;
      held_root_q <= root_slot;
      held_leaf_q <= leaf_slot;
      held_spec_q <= leaf_req_speculative_o;
      held_retry_q <= leaf_retry;

      if (allocate) begin
        reserved_q[tail_q] <= 1'b1;
        tail_q <= tail_q + 1'b1;
        flit_q <= last_flit ? '0 : flit_q + 1'b1;
      end
      if (completion_valid) complete_q[completion_idx] <= 1'b1;
      if (retire) begin
        reserved_q[head_q] <= 1'b0;
        complete_q[head_q] <= 1'b0;
        head_q <= head_q + 1'b1;
      end
    end
  end

  // Flags guard the payload arrays, so they need no reset.
  always_ff @(posedge clk_i) begin
    if (allocate) result_id_q[tail_q] <= req_i.a_x_id;
    if (completion_valid) result_q[completion_idx] <= completion;
  end

  // pragma translate_off
  initial begin
    assert (2 ** ResultWidth == MAX_IN_FLIGHT && MAX_IN_FLIGHT >= 2);
    assert (ACTIVE_SLOTS >= 1);
    assert (SlotWidth <= $bits(req_i.a_x_id));
    assert (2 ** LeafShift == BITS_PER_LEAF_FLIT);
  end
  // pragma translate_on
endmodule
