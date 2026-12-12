use std::collections::{HashMap, HashSet};
use std::net::Ipv4Addr;
use std::time::Instant;

use serde::{Deserialize, Serialize};

use connections::Uuid;

/// A TCP port a runner's processes listen on.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash, PartialOrd, Ord, Serialize, Deserialize)]
pub struct ListeningPort {
    pub port: i64,
    /// Listens on every interface, so other devices on the network reach it too (not only this machine).
    pub exposed: bool,
}

/// What a runner costs and serves right now, summed over its process and everything it started.
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct RunnerStats {
    /// Percent of one core over the last sample interval; none until two samples exist.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub cpu: Option<f64>,
    /// Bytes of memory: resident set on Linux, physical footprint on macOS.
    pub memory: u64,
    pub processes: i64,
    pub ports: Vec<ListeningPort>,
}

/// Reads processes without spawning `ps`: a process's descendants, their CPU time and memory,
/// and the TCP ports they listen on. From `/proc` on Linux; on macOS through libproc. Only the
/// user's own processes are looked at, which is all a runner starts.
pub struct ProcessInspector;

/// A measurement of one runner: its stats, and the CPU time it had used, for the next sample.
#[derive(Clone, Debug)]
pub struct Sample {
    pub stats: RunnerStats,
    /// Nanoseconds.
    cpu_time: u64,
    time: Instant,
}

impl ProcessInspector {
    /// Measures each root process and its descendants. `previous` gives each its last sample, to
    /// turn CPU time into a percentage. Walks every process of the user: call it off the main loop.
    pub fn sample(roots: &HashMap<Uuid, i32>, previous: &HashMap<Uuid, Sample>) -> HashMap<Uuid, Sample> {
        if roots.is_empty() {
            return HashMap::new();
        }
        let children = system::children_by_parent();
        let now = Instant::now();
        // A card started under another card counts only toward its own root, never twice.
        let root_set: HashSet<i32> = roots.values().copied().collect();
        let trees: HashMap<Uuid, Vec<i32>> = roots.iter().map(|(id, root)| (*id, Self::descendants(*root, &children, &root_set))).collect();
        let all: Vec<i32> = trees.values().flatten().copied().collect();
        let listening = system::listening_ports(&all);
        trees
            .into_iter()
            .map(|(id, tree)| {
                let (mut cpu_time, mut memory) = (0u64, 0u64);
                let mut ports: HashMap<i64, bool> = HashMap::new();
                for pid in &tree {
                    if let Some((cpu, resident)) = system::usage(*pid) {
                        cpu_time += cpu;
                        memory += resident;
                    }
                    // A port on both IPv4 and IPv6 shows once, exposed if either is.
                    for port in listening.get(pid).into_iter().flatten() {
                        *ports.entry(port.port).or_default() |= port.exposed;
                    }
                }
                let cpu = previous.get(&id).filter(|last| now > last.time && cpu_time >= last.cpu_time).map(|last| (cpu_time - last.cpu_time) as f64 / (now - last.time).as_nanos() as f64 * 100.0);
                let mut ports: Vec<ListeningPort> = ports.into_iter().map(|(port, exposed)| ListeningPort { port, exposed }).collect();
                ports.sort();
                (id, Sample { stats: RunnerStats { cpu, memory, processes: tree.len() as i64, ports }, cpu_time, time: now })
            })
            .collect()
    }

    /// `root` and every process below it, leaving out the subtrees of `stopping_at`'s other roots.
    fn descendants(root: i32, children: &HashMap<i32, Vec<i32>>, stopping_at: &HashSet<i32>) -> Vec<i32> {
        let mut result = vec![root];
        let mut seen: HashSet<i32> = HashSet::from([root]);
        let mut index = 0;
        while index < result.len() {
            for child in children.get(&result[index]).into_iter().flatten() {
                if !stopping_at.contains(child) && seen.insert(*child) {
                    result.push(*child);
                }
            }
            index += 1;
        }
        result
    }

    /// This machine's address on the local network, for ports other devices can reach: the
    /// first IPv4 address of an interface that is up and isn't loopback (`en0` first on a Mac,
    /// and never a container bridge).
    pub fn network_address() -> Option<String> {
        let mut candidates: Vec<(String, String)> = Vec::new();
        // SAFETY: getifaddrs fills a list freed below; each entry is read while the list lives,
        // and an address is read as sockaddr_in only when its family says it is one.
        unsafe {
            let mut list: *mut libc::ifaddrs = std::ptr::null_mut();
            if libc::getifaddrs(&mut list) != 0 {
                return None;
            }
            let mut entry = list;
            while !entry.is_null() {
                let interface = &*entry;
                entry = interface.ifa_next;
                let up = interface.ifa_flags & libc::IFF_UP as u32 != 0 && interface.ifa_flags & libc::IFF_LOOPBACK as u32 == 0;
                if !up || interface.ifa_addr.is_null() || (*interface.ifa_addr).sa_family as i32 != libc::AF_INET {
                    continue;
                }
                let address = (*(interface.ifa_addr as *const libc::sockaddr_in)).sin_addr.s_addr;
                let name = std::ffi::CStr::from_ptr(interface.ifa_name).to_string_lossy().into_owned();
                candidates.push((name, Ipv4Addr::from(u32::from_be(address)).to_string()));
            }
            libc::freeifaddrs(list);
        }
        if cfg!(target_os = "macos") {
            candidates.retain(|(name, _)| name.starts_with("en"));
            // en0 is the built-in Wi-Fi (or Ethernet) on every Mac.
            candidates.sort_by_key(|(name, _)| name != "en0");
        } else {
            candidates.retain(|(name, _)| !["docker", "br-", "veth", "virbr", "cni", "flannel", "tun", "tap"].iter().any(|prefix| name.starts_with(prefix)));
        }
        candidates.into_iter().next().map(|(_, address)| address)
    }
}

#[cfg(target_os = "linux")]
mod system {
    use std::collections::{HashMap, HashSet};
    use std::os::unix::fs::MetadataExt;

    use super::ListeningPort;

    /// Parent, CPU ticks and resident pages of `pid`, from `/proc/<pid>/stat`.
    fn stat(pid: i32) -> Option<(i32, u64, u64)> {
        let text = std::fs::read_to_string(format!("/proc/{pid}/stat")).ok()?;
        // The name, in parentheses, may hold spaces and parentheses of its own.
        let fields: Vec<&str> = text.get(text.rfind(')')? + 1..)?.split_ascii_whitespace().collect();
        // From the state (field 3): parent is 4, utime 14, stime 15, rss 24.
        Some((fields.get(1)?.parse().ok()?, fields.get(11)?.parse::<u64>().ok()? + fields.get(12)?.parse::<u64>().ok()?, fields.get(21)?.parse().ok()?))
    }

    /// The user's processes by parent.
    pub fn children_by_parent() -> HashMap<i32, Vec<i32>> {
        // SAFETY: getuid only reads the process's credentials.
        let user = unsafe { libc::getuid() };
        let mut children: HashMap<i32, Vec<i32>> = HashMap::new();
        for entry in std::fs::read_dir("/proc").into_iter().flatten().flatten() {
            let Some(pid) = entry.file_name().to_str().and_then(|name| name.parse::<i32>().ok()) else { continue };
            if entry.metadata().is_ok_and(|metadata| metadata.uid() == user) {
                if let Some((parent, _, _)) = stat(pid) {
                    children.entry(parent).or_default().push(pid);
                }
            }
        }
        children
    }

    /// CPU time used (nanoseconds) and resident memory (bytes).
    pub fn usage(pid: i32) -> Option<(u64, u64)> {
        let (_, ticks, pages) = stat(pid)?;
        // SAFETY: sysconf only reads system constants.
        let (per_second, page) = unsafe { (libc::sysconf(libc::_SC_CLK_TCK).max(1) as u64, libc::sysconf(libc::_SC_PAGESIZE).max(1) as u64) };
        Some((ticks * 1_000_000_000 / per_second, pages * page))
    }

    /// The TCP ports each of `pids` listens on: its sockets (`/proc/<pid>/fd`) among the
    /// listening ones of `/proc/net/tcp` and `tcp6`.
    pub fn listening_ports(pids: &[i32]) -> HashMap<i32, Vec<ListeningPort>> {
        let mut listening: HashMap<u64, ListeningPort> = HashMap::new();
        for table in ["/proc/net/tcp", "/proc/net/tcp6"] {
            for line in std::fs::read_to_string(table).unwrap_or_default().lines().skip(1) {
                let fields: Vec<&str> = line.split_ascii_whitespace().collect();
                let (Some(local), Some(&"0A"), Some(inode)) = (fields.get(1), fields.get(3), fields.get(9).and_then(|inode| inode.parse::<u64>().ok())) else { continue };
                let Some((address, port)) = local.rsplit_once(':') else { continue };
                let Ok(port) = i64::from_str_radix(port, 16) else { continue };
                if port > 0 {
                    listening.insert(inode, ListeningPort { port, exposed: !is_loopback(address) });
                }
            }
        }
        let mut result = HashMap::new();
        if listening.is_empty() {
            return result;
        }
        for pid in pids {
            let mut seen = HashSet::new();
            for entry in std::fs::read_dir(format!("/proc/{pid}/fd")).into_iter().flatten().flatten() {
                let Ok(target) = std::fs::read_link(entry.path()) else { continue };
                let inode = target.to_str().and_then(|target| target.strip_prefix("socket:[")?.strip_suffix(']')?.parse::<u64>().ok());
                if let Some(port) = inode.and_then(|inode| listening.get(&inode)).filter(|port| seen.insert(**port)) {
                    result.entry(*pid).or_insert_with(Vec::new).push(*port);
                }
            }
        }
        result
    }

    /// An address as `/proc/net/tcp` prints it: each 32-bit word of the network-order bytes in
    /// hex, as this machine reads it.
    fn is_loopback(address: &str) -> bool {
        let words: Vec<[u8; 4]> = address.as_bytes().chunks(8).filter_map(|word| u32::from_str_radix(std::str::from_utf8(word).ok()?, 16).ok()).map(u32::to_ne_bytes).collect();
        match words.as_slice() {
            [v4] => v4[0] == 127,
            // ::1, and 127.0.0.0/8 mapped into IPv6.
            [a, b, c, d] => (*a == [0; 4] && *b == [0; 4]) && ((*c == [0; 4] && *d == [0, 0, 0, 1]) || (*c == [0, 0, 0xFF, 0xFF] && d[0] == 127)),
            _ => false,
        }
    }

    #[cfg(test)]
    #[test]
    fn loopback_addresses_are_told_apart() {
        if cfg!(target_endian = "little") {
            assert!(is_loopback("0100007F"));
            assert!(!is_loopback("00000000"));
            assert!(is_loopback("00000000000000000000000001000000"));
            assert!(is_loopback("0000000000000000FFFF00000100007F"));
            assert!(!is_loopback("00000000000000000000000000000000"));
        }
    }
}

#[cfg(target_os = "macos")]
mod system {
    use std::collections::HashMap;

    use super::ListeningPort;

    /// The user's processes by parent, from one sysctl call (as Swift does).
    pub fn children_by_parent() -> HashMap<i32, Vec<i32>> {
        let mut children: HashMap<i32, Vec<i32>> = HashMap::new();
        // SAFETY: sysctl is given a buffer of the size it is told and reads no more than it filled.
        unsafe {
            let mut mib = [libc::CTL_KERN, libc::KERN_PROC, libc::KERN_PROC_UID, libc::getuid() as i32];
            let mut size = 0usize;
            if libc::sysctl(mib.as_mut_ptr(), 4, std::ptr::null_mut(), &mut size, std::ptr::null_mut(), 0) != 0 || size == 0 {
                return children;
            }
            // Processes may start between the two calls.
            size += size / 4;
            let mut buffer = vec![0u8; size];
            if libc::sysctl(mib.as_mut_ptr(), 4, buffer.as_mut_ptr().cast(), &mut size, std::ptr::null_mut(), 0) != 0 {
                return children;
            }
            for proc in buffer[..size].chunks_exact(KINFO_PROC_SIZE) {
                let field = |offset: usize| i32::from_ne_bytes(proc[offset..offset + 4].try_into().unwrap());
                children.entry(field(KP_EPROC_E_PPID)).or_default().push(field(KP_PROC_P_PID));
            }
        }
        children
    }

    /// CPU time used (nanoseconds) and physical footprint (bytes).
    #[allow(deprecated)] // libc points at the `mach2` crate for the timebase; one call isn't worth a dependency.
    pub fn usage(pid: i32) -> Option<(u64, u64)> {
        // SAFETY: both calls fill a struct of the type their flavor names.
        unsafe {
            let mut info: libc::rusage_info_v2 = std::mem::zeroed();
            if libc::proc_pid_rusage(pid, libc::RUSAGE_INFO_V2, (&mut info as *mut libc::rusage_info_v2).cast()) != 0 {
                return None;
            }
            // Times are in Mach ticks, which are not nanoseconds on Apple silicon.
            let mut timebase = libc::mach_timebase_info { numer: 1, denom: 1 };
            libc::mach_timebase_info(&mut timebase);
            let ticks = info.ri_user_time + info.ri_system_time;
            Some((ticks * timebase.numer as u64 / timebase.denom.max(1) as u64, info.ri_phys_footprint))
        }
    }

    /// The TCP ports each of `pids` listens on, from each process's socket descriptors.
    pub fn listening_ports(pids: &[i32]) -> HashMap<i32, Vec<ListeningPort>> {
        let mut result: HashMap<i32, Vec<ListeningPort>> = HashMap::new();
        for pid in pids {
            let ports = ports_of(*pid);
            if !ports.is_empty() {
                result.insert(*pid, ports);
            }
        }
        result
    }

    // <sys/proc_info.h> and <sys/sysctl.h> layouts, which the libc crate lacks. The structs are
    // read as bytes at the offsets the headers give (64-bit macOS), not mirrored field by field.
    /// sizeof(struct kinfo_proc): `kp_proc` (extern_proc, 296 bytes) then `kp_eproc`.
    const KINFO_PROC_SIZE: usize = 648;
    /// offsetof(kinfo_proc, kp_proc.p_pid).
    const KP_PROC_P_PID: usize = 40;
    /// offsetof(kinfo_proc, kp_eproc.e_ppid): 296 + 264.
    const KP_EPROC_E_PPID: usize = 560;
    const PROC_PIDFDSOCKETINFO: i32 = 3;
    const SOCKINFO_TCP: i32 = 2;
    const TSI_S_LISTEN: i32 = 1;
    const INI_IPV4: u8 = 0x1;
    /// sizeof(struct socket_fdinfo): proc_fileinfo (24) + socket_info (768).
    const SOCKET_FDINFO_SIZE: usize = 792;
    // Offsets in socket_fdinfo: `psi` starts at 24; soi_kind at psi + 232; the soi_proto union at
    // psi + 240, where `pri_tcp.tcpsi_ini` (in_sockinfo) has insi_lport at +4, insi_vflag at +24,
    // insi_laddr at +48 (an in4in6_addr, so the IPv4 address at +12), and `tcpsi_state` follows at +80.
    const SOI_KIND: usize = 24 + 232;
    const TCP: usize = 24 + 240;
    const INSI_LPORT: usize = TCP + 4;
    const INSI_VFLAG: usize = TCP + 24;
    const INSI_LADDR: usize = TCP + 48;
    const TCPSI_STATE: usize = TCP + 80;

    /// The TCP ports `pid` listens on.
    fn ports_of(pid: i32) -> Vec<ListeningPort> {
        let mut ports = Vec::new();
        // SAFETY: each call is given a buffer of the size it is told; the socket info is read
        // from the bytes it filled, at the offsets above.
        unsafe {
            let bytes = libc::proc_pidinfo(pid, libc::PROC_PIDLISTFDS, 0, std::ptr::null_mut(), 0);
            if bytes <= 0 {
                return ports;
            }
            let stride = std::mem::size_of::<libc::proc_fdinfo>();
            let mut fds: Vec<libc::proc_fdinfo> = vec![std::mem::zeroed(); bytes as usize / stride];
            let filled = libc::proc_pidinfo(pid, libc::PROC_PIDLISTFDS, 0, fds.as_mut_ptr().cast(), bytes);
            if filled <= 0 {
                return ports;
            }
            for fd in fds.iter().take(filled as usize / stride).filter(|fd| fd.proc_fdtype == libc::PROX_FDTYPE_SOCKET as u32) {
                let mut info = [0u8; SOCKET_FDINFO_SIZE];
                let size = libc::proc_pidfdinfo(pid, fd.proc_fd, PROC_PIDFDSOCKETINFO, info.as_mut_ptr().cast(), SOCKET_FDINFO_SIZE as i32);
                let i32_at = |offset: usize| i32::from_ne_bytes(info[offset..offset + 4].try_into().unwrap());
                if size != SOCKET_FDINFO_SIZE as i32 || i32_at(SOI_KIND) != SOCKINFO_TCP || i32_at(TCPSI_STATE) != TSI_S_LISTEN {
                    continue;
                }
                // The port is in network order in the low 16 bits.
                let port = u16::from_be(i32_at(INSI_LPORT) as u16) as i64;
                if port == 0 {
                    continue;
                }
                let exposed = if info[INSI_VFLAG] & INI_IPV4 != 0 {
                    // The first byte 127 is loopback.
                    info[INSI_LADDR + 12] != 127
                } else {
                    info[INSI_LADDR..INSI_LADDR + 16] != std::net::Ipv6Addr::LOCALHOST.octets()
                };
                ports.push(ListeningPort { port, exposed });
            }
        }
        ports
    }

    #[cfg(test)]
    mod tests {
        use super::*;

        #[test]
        fn a_listener_of_this_process_is_reported_not_exposed() {
            let listener = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
            let port = listener.local_addr().unwrap().port() as i64;
            let pid = std::process::id() as i32;
            let found = listening_ports(&[pid]);
            assert!(found[&pid].contains(&ListeningPort { port, exposed: false }), "{found:?}");
            assert!(children_by_parent().values().flatten().any(|child| *child == pid));
        }
    }
}

#[cfg(not(any(target_os = "linux", target_os = "macos")))]
mod system {
    use std::collections::HashMap;

    use super::ListeningPort;

    pub fn children_by_parent() -> HashMap<i32, Vec<i32>> {
        HashMap::new()
    }
    pub fn usage(_pid: i32) -> Option<(u64, u64)> {
        None
    }
    pub fn listening_ports(_pids: &[i32]) -> HashMap<i32, Vec<ListeningPort>> {
        HashMap::new()
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_runner_under_another_runner_is_counted_once() {
        // 1 -> 2 -> 3 -> 4, and 1 -> 5. Roots 1 and 3: 3's subtree belongs to 3 alone.
        let children = HashMap::from([(1, vec![2, 5]), (2, vec![3]), (3, vec![4])]);
        let roots = HashSet::from([1, 3]);
        assert_eq!(ProcessInspector::descendants(1, &children, &roots), vec![1, 2, 5]);
        assert_eq!(ProcessInspector::descendants(3, &children, &roots), vec![3, 4]);
        assert_eq!(ProcessInspector::descendants(1, &children, &HashSet::new()), vec![1, 2, 5, 3, 4]);
    }
}
