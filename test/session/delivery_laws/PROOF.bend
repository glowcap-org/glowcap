import Base
import ./LAWS.bend as L

def L.deliver_only_owns_no_result_slot(serial): {==}

def L.resolver_only_keeps_its_callback_and_private_answer(serial, resolver): {==}

def L.a_pipelined_result_uses_the_requested_wire_slot(serial, position, resolver): {==}

def L.wire_answer_descriptors_cannot_name_resolver_only_results(serial, position, resolver): {==}

def L.a_wire_answer_descriptor_addresses_only_its_position(serial, position, other, resolver): {==}
