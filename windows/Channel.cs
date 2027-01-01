using System;
using System.IO;
using System.Net;
using System.Net.Sockets;
using System.Threading;

namespace WindowsToVm
{
    // The direct way into a VM for the bytes of a file. Hyper-V connects this PC with one VM,
    // chosen by its ID, without a network. PowerShell Direct turns every byte into text first,
    // which made copying the slowest part of a test. Both ends know a secret that came through
    // the verified session, so no other program on either side can take the place of one.
    // The caller compares the SHA-256 afterwards, as with every other way.
    public static class Channel
    {
        internal const int Block = 1048576, Word = 32;

        // The address of Hyper-V sockets: the VM, then a number that both ends agreed on.
        sealed class Place : EndPoint
        {
            readonly Guid vm, service;
            internal Place(Guid vm, Guid service) { this.vm = vm; this.service = service; }
            public override AddressFamily AddressFamily { get { return (AddressFamily)34; } }
            public override EndPoint Create(SocketAddress address) { return this; }
            public override SocketAddress Serialize()
            {
                var address = new SocketAddress((AddressFamily)34, 36);
                byte[] first = vm.ToByteArray(), second = service.ToByteArray();
                for (int i = 0; i < 16; i++) { address[4 + i] = first[i]; address[20 + i] = second[i]; }
                return address;
            }
        }

        public static byte[] Secret()
        {
            var secret = new byte[2 * Word];
            using (var random = System.Security.Cryptography.RandomNumberGenerator.Create()) random.GetBytes(secret);
            return secret;
        }

        // Sends the file to the VM, or writes what the VM sends. The VM listens already.
        public static void Copy(Guid vm, Guid service, byte[] secret, string path, long length, bool send)
        {
            using (var socket = new Socket((AddressFamily)34, SocketType.Stream, (ProtocolType)1))
            {
                socket.SendTimeout = socket.ReceiveTimeout = 30000;
                var going = socket.BeginConnect(new Place(vm, service), null, null);
                if (!going.AsyncWaitHandle.WaitOne(5000)) throw new TimeoutException();
                socket.EndConnect(going);
                // The other end shows the first half before it gets the second.
                var word = new byte[Word];
                Fill(socket, word, Word);
                int wrong = 0;
                for (int i = 0; i < Word; i++) wrong |= word[i] ^ secret[i];
                if (wrong != 0) throw new InvalidDataException();
                Push(socket, secret, Word, Word);
                var block = new byte[Block];
                using (var file = new FileStream(path, send ? FileMode.Open : FileMode.CreateNew, send ? FileAccess.Read : FileAccess.Write, FileShare.Read, 4096, FileOptions.SequentialScan))
                    for (long left = length; left > 0; )
                    {
                        int size = (int)Math.Min(left, Block);
                        if (send)
                        {
                            size = file.Read(block, 0, size);
                            if (size == 0) throw new EndOfStreamException();
                            Push(socket, block, 0, size);
                        }
                        else
                        {
                            Fill(socket, block, size);
                            file.Write(block, 0, size);
                        }
                        left -= size;
                    }
                if (send)
                {
                    // Closing at once could drop what is still on its way.
                    socket.Shutdown(SocketShutdown.Send);
                    Fill(socket, word, 1);
                }
                else Push(socket, new byte[1], 0, 1);
            }
        }

        static void Push(Socket socket, byte[] data, int start, int size)
        {
            while (size > 0) { int sent = socket.Send(data, start, size, SocketFlags.None); start += sent; size -= sent; }
        }

        static void Fill(Socket socket, byte[] data, int size)
        {
            for (int got = 0; got < size; )
            {
                int read = socket.Receive(data, got, size - got, SocketFlags.None);
                if (read <= 0) throw new EndOfStreamException();
                got += read;
            }
        }
    }
}
