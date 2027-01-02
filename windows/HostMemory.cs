namespace WindowsToVm
{
    // The one rule for the memory of this PC, in GB. Hyper-V gives a VM all the memory of its
    // start at once, pushes other programs out of it when it must, and keeps nothing back for
    // Windows itself. A VM of 4 GB took 4.24 GB when it was measured. So 1 GB stays for Windows
    // and the programs of the user, however many VMs start together.
    public static class HostMemory
    {
        public const int Kept = 1;

        // needs: what the VMs that start together get at their start.
        public static bool Fits(double free, double needs) { return free >= needs + Kept; }
    }
}
