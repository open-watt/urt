// Raw NAND flash behind a controller that corrects errors in hardware. Transfers whole pages; the caller tracks bad blocks from each block's marker.
//
// One operation runs at a time and completes from the controller's interrupt, or inside nand_abort. Each backend exports:
//   bool nand_hw_open(out NandGeometry geometry);
//   void nand_hw_submit(ref NandOperation operation, uint page, ubyte[] data);  // a tail_size buffer reads the end of the page, no data its bad-block marker
//   void nand_hw_program(ref NandOperation operation, uint page, const(ubyte)[] data);
//   void nand_hw_erase(ref NandOperation operation, uint page);
//   bool nand_hw_abort(ref NandOperation operation);  // whether it stalled
module urt.driver.nand;

import urt.atomic;
import urt.attribute : critical;
import urt.result : InternalResult, Result;

version (IPQ6010)
    import urt.driver.qualcomm.nand;

nothrow @nogc:


version (IPQ6010)
    enum bool has_nand = true;
else
    enum bool has_nand = false;

struct NandGeometry
{
    uint page_size;
    uint tail_size; // what nand_read_tail returns
    uint pages_per_block;
    uint blocks;

    uint block_size() const nothrow @nogc
        => page_size * pages_per_block;
}

enum NandError : ubyte
{
    none,
    bus,
    uncorrectable,
    rejected, // the program or erase failed in the device, so the block may be wearing out
    stalled,
}

enum NandOperationState : uint
{
    idle,
    pending,
    complete,
    error,
}

struct NandOperation
{
nothrow @nogc:
    // Runs in the completion interrupt, or in the caller's thread from nand_abort. It must be @critical and must not block, allocate or submit. Returns
    // whether the platform should yield to a thread it woke.
    alias Callback = bool function(ref NandOperation operation, bool in_interrupt) nothrow @nogc;

    void* user_data;
    Callback callback;

    NandOperationState state() const
        => cast(NandOperationState)atomicLoad!(MemoryOrder.acquire)(_state);

    bool is_pending() const
        => state == NandOperationState.pending;

    NandError error() const
    {
        assert(!is_pending);
        return _error;
    }

    // The most bits corrected in any one codeword of the page.
    uint corrected() const
    {
        assert(!is_pending);
        return _corrected;
    }

    // Valid only after nand_read_marker. The factory writes a value other than 0xFF in a bad block's first pages.
    ubyte marker() const
    {
        assert(!is_pending);
        return _marker;
    }

package:
    shared uint _state;
    NandError _error;
    ubyte _corrected;
    ubyte _marker;
}

static if (has_nand):

// Identifies the device. A failure is final, because the controller may still hold part of the command. So is a stall.
Result nand_open(out NandGeometry geometry)
{
    if (_geometry.blocks)
    {
        geometry = _geometry;
        return Result.success;
    }
    if (_stalled || !nand_hw_open(_geometry))
    {
        _stalled = true;
        _geometry = NandGeometry();
        return InternalResult.failed;
    }
    geometry = _geometry;
    return Result.success;
}

// Reads and corrects one page. The operation and buffer must outlive completion, and an error leaves the buffer's contents undefined.
// An erased page with a flipped bit is uncorrectable, because it has no parity to tell it from damaged data.
Result nand_read_page(ref NandOperation operation, uint page, ubyte[] data)
    => data.length && data.length == _geometry.page_size ? submit!nand_hw_submit(operation, page, data) : InternalResult.invalid_parameter;

// Reads and corrects only the end of a page, which is quicker. It says nothing about the rest of the page.
Result nand_read_tail(ref NandOperation operation, uint page, ubyte[] data)
    => data.length && data.length == _geometry.tail_size ? submit!nand_hw_submit(operation, page, data) : InternalResult.invalid_parameter;

Result nand_read_marker(ref NandOperation operation, uint page)
    => submit!nand_hw_submit(operation, page, null);

// Programs one erased page. Program the pages of a block in ascending order. The data is copied before this returns.
Result nand_program_page(ref NandOperation operation, uint page, const(ubyte)[] data)
    => data.length && data.length == _geometry.page_size ? submit!nand_hw_program(operation, page, data) : InternalResult.invalid_parameter;

Result nand_erase_block(ref NandOperation operation, uint block)
    => block < _geometry.blocks ? submit!nand_hw_erase(operation, block * _geometry.pages_per_block) : InternalResult.invalid_parameter;

// Completes a pending operation now, with its result if the hardware had finished. After a real stall the driver refuses all further work, because
// the controller may still hold part of the abandoned command.
void nand_abort(ref NandOperation operation)
{
    if (!operation.is_pending)
        return;
    if (nand_hw_abort(operation))
    {
        _stalled = true;
        _geometry = NandGeometry();
    }
}


package:

@critical bool nand_complete(ref NandOperation operation, NandError error, uint corrected, ubyte marker, bool in_interrupt)
{
    operation._error = error;
    operation._corrected = cast(ubyte)corrected;
    operation._marker = marker;
    _active = null;
    atomicStore!(MemoryOrder.release)(operation._state, error == NandError.none ? NandOperationState.complete : NandOperationState.error);
    return operation.callback ? operation.callback(operation, in_interrupt) : false;
}


private:

__gshared NandGeometry _geometry;
__gshared NandOperation* _active;
__gshared bool _stalled;

Result submit(alias hw_submit, Args...)(ref NandOperation operation, uint page, Args args)
{
    if (_active || operation.is_pending || page >= _geometry.blocks * _geometry.pages_per_block)
        return InternalResult.invalid_parameter;
    _active = &operation;
    atomicStore!(MemoryOrder.release)(operation._state, NandOperationState.pending);
    hw_submit(operation, page, args);
    return Result.success;
}
