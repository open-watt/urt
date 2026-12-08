module urt.driver.timer_queue;

nothrow @nogc:

// Advance a due deadline to the first future occurrence on its original grid.
ulong next_periodic_deadline(ulong scheduled, ulong period, ulong now)
{
    immutable elapsed = now - scheduled;
    immutable delay = period - (elapsed < period ? elapsed : elapsed % period);
    return delay < ulong.max - now ? now + delay : ulong.max;
}

// An intrusive deadline queue. The owner supplies storage and synchronization.
struct TimerQueue(Node)
{
nothrow @nogc:
    Node* front()
        => _head;

    ulong deadline() const
        => _head ? _head.deadline : ulong.max;

    void insert(ref Node node)
    {
        auto link = &_head;
        while (*link && (*link).deadline <= node.deadline)
            link = &(*link).next;
        node.next = *link;
        *link = &node;
    }

    bool remove(ref Node node)
    {
        auto link = &_head;
        while (*link && *link !is &node)
            link = &(*link).next;
        if (!*link)
            return false;
        unlink(link);
        return true;
    }

    // A zero limit removes every match. Dispose receives each detached node.
    uint remove_matching(Policy)(ref Policy policy, uint limit)
    {
        auto link = &_head;
        uint removed = 0;
        while (*link)
        {
            if (!policy.matches(**link))
            {
                link = &(*link).next;
                continue;
            }
            policy.dispose(unlink(link));
            if (++removed == limit)
                break;
        }
        return removed;
    }

    Node* pop_due(ulong now)
    {
        if (!_head || now < _head.deadline)
            return null;
        return unlink(&_head);
    }

private:
    Node* _head;

    static Node* unlink(Node** link)
    {
        auto node = *link;
        *link = node.next;
        node.next = null;
        return node;
    }
}

unittest
{
    struct Entry
    {
        Entry* next;
        ulong deadline;
    }

    TimerQueue!Entry queue;
    Entry[5] entries;
    foreach (i, ref entry; entries)
    {
        entry.deadline = i + 1;
        queue.insert(entry);
    }

    static struct RemoveOdd
    {
        uint disposed;

        bool matches(ref Entry entry) nothrow @nogc
            => (entry.deadline & 1) != 0;

        void dispose(Entry* entry) nothrow @nogc
        {
            assert(entry.next is null);
            ++disposed;
        }
    }

    RemoveOdd removal;
    assert(queue.remove_matching(removal, 1) == 1 && queue.deadline() == 2);
    assert(queue.remove_matching(removal, 0) == 2 && removal.disposed == 3);
    assert(queue.pop_due(5) is &entries[1]);
    assert(queue.pop_due(5) is &entries[3]);
    assert(queue.pop_due(5) is null);
}
