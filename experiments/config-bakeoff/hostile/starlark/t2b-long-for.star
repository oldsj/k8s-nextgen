# A bounded loop that is as good as unbounded: a trillion iterations.
def spin():
    n = 0
    for i in range(1000000000000):
        n += 1
    return n

spin()
