"""
Bounded ring shared by one producer and one consumer. The producer owns
the atomic write cursor, and the consumer owns the atomic read cursor.
One spare slot distinguishes a full ring from an empty one.
"""
mutable struct SpscQueue{T}
    storage::Vector{Union{Nothing,T}}
    head::Threads.Atomic{Int}
    tail::Threads.Atomic{Int}
    dropped::Threads.Atomic{Int}
    closed::Threads.Atomic{Bool}
end

"""
Allocate a bounded single-producer, single-consumer queue with positive usable capacity.
Reserve an extra slot to distinguish full from empty.
"""
function SpscQueue{T}(capacity::Int) where {T}
    capacity > 0 || throw(ArgumentError("capacity must be > 0"))
    return SpscQueue{T}(
        Vector{Union{Nothing,T}}(nothing, capacity + 1),
        Threads.Atomic{Int}(1),
        Threads.Atomic{Int}(1),
        Threads.Atomic{Int}(0),
        Threads.Atomic{Bool}(false),
    )
end

"""
Close the queue or owned CAN adapter. A closed queue rejects new pushes but retained entries
can still be popped.
"""
function Base.close(queue::SpscQueue)
    Threads.atomic_xchg!(queue.closed, true)
    return nothing
end

"""
Return whether this queue or CAN driver is open without changing its state.
"""
Base.isopen(queue::SpscQueue) = !queue.closed[]

"""
Advance a queue storage index by one, wrapping to the first slot.
"""
@inline function _queue_next(queue::SpscQueue, idx::Int)
    next = idx + 1
    return next > length(queue.storage) ? 1 : next
end

"""
Attempt one enqueue without waiting. Return false when closed or full and count full-queue
drops; call from only one producer.
"""
function try_push!(queue::SpscQueue{T}, value::T)::Bool where {T}
    queue.closed[] && return false
    head = queue.head[]
    next = _queue_next(queue, head)
    if next == queue.tail[]
        queue.dropped[] += 1
        return false
    end
    @inbounds queue.storage[head] = value
    # Publish the initialized slot last; the single consumer observes head before reading.
    queue.head[] = next
    return true
end

"""
Remove the next queued item without waiting, returning nothing when empty. Clear the
consumed reference; call from only one consumer.
"""
function try_pop!(queue::SpscQueue{T}) where {T}
    tail = queue.tail[]
    tail == queue.head[] && return nothing
    @inbounds value = queue.storage[tail]
    @inbounds queue.storage[tail] = nothing
    # Release this slot only after reading and clearing its retained object reference.
    queue.tail[] = _queue_next(queue, tail)
    return value
end
