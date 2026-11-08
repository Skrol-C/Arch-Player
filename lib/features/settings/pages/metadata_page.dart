import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:url_launcher/url_launcher.dart';

import '../../../core/log.dart';
import '../../discogs/discogs_service.dart';
import '../../metadata/metadata_providers.dart';
import '../widgets/arch_switch.dart';
import '../widgets/setting_bits.dart';

/// Metadata: which lane every fact comes from, plus the one display
/// toggle the song page actually reads. Lanes are informational only.
/// each row names its source so credit is never ambient.
class MetadataPage extends ConsumerWidget {
  const MetadataPage({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    ArchLog.i('nav', 'metadata settings open');
    final showMusical = ref.watch(showMusicalProvider);
    return Scaffold(
      appBar: AppBar(title: const Text('Metadata')),
      body: ListView(
        padding: const EdgeInsets.fromLTRB(20, 12, 20, 40),
        children: [
          SettingGroup(
            title: 'Display',
            children: [
              ListTile(
                leading: Container(
                  width: 40,
                  height: 40,
                  decoration: BoxDecoration(
                    color: Theme.of(
                      context,
                    ).colorScheme.surfaceContainerHighest,
                    borderRadius: BorderRadius.circular(12),
                  ),
                  child: const Icon(
                    Icons.graphic_eq_rounded,
                    color: Color(0xFFFC3C44),
                  ),
                ),
                title: const Text(
                  'Harmonic section',
                  style: TextStyle(fontWeight: FontWeight.w600),
                ),
                subtitle: Text(
                  showMusical
                      ? 'On, BPM and key show on song pages'
                      : 'Off, harmonic details hidden',
                  maxLines: 2,
                  style: TextStyle(
                    color: Theme.of(
                      context,
                    ).colorScheme.onSurfaceVariant,
                    fontSize: 13,
                  ),
                ),
                trailing: ArchSwitch(
                  value: showMusical,
                  onChanged: (_) => ref
                      .read(showMusicalProvider.notifier)
                      .toggle(),
                ),
                onTap: () => ref
                    .read(showMusicalProvider.notifier)
                    .toggle(),
              ),
            ],
          ),
          const SettingGroup(
            title: 'Providers',
            children: [
              SettingRow(
                icon: Icons.fingerprint_rounded,
                title: 'MusicBrainz',
                subtitle: 'Identity + discography, 1 req/s gated',
              ),
              SettingRow(
                icon: Icons.portrait_rounded,
                title: 'Deezer',
                subtitle: 'Portraits, fans, top tracks, track numbers',
              ),
              SettingRow(
                icon: Icons.article_rounded,
                title: 'Last.fm',
                subtitle: 'Biographies',
              ),
              SettingRow(
                icon: Icons.image_rounded,
                title: 'fanart.tv',
                subtitle: 'Hi-res thumbs + true artist wordmarks',
              ),
              SettingRow(
                icon: Icons.album_rounded,
                title: 'iTunes',
                subtitle: 'Release facts where Deezer draws blank',
              ),
              SettingRow(
                icon: Icons.speed_rounded,
                title: 'GetSongBPM',
                subtitle: 'Tempo + key when tags carry neither',
              ),
              SettingRow(
                icon: Icons.album_rounded,
                title: 'Genius',
                subtitle: 'Per-line annotations in the player',
              ),
              SettingRow(
                icon: Icons.album_outlined,
                title: 'Discogs',
                subtitle: 'Bios, release facts, genres, label art',
              ),
            ],
          ),
          _DiscogsCard(),
        ],
      ),
    );
  }
}

/// Discogs needs your own token (their unauthenticated tier is being
/// retired, and a shared secret cannot live in an open-source app).
/// Kept here, on device, in prefs.
class _DiscogsCard extends ConsumerStatefulWidget {
  @override
  ConsumerState<_DiscogsCard> createState() => _DiscogsCardState();
}

class _DiscogsCardState extends ConsumerState<_DiscogsCard> {
  final _controller = TextEditingController();
  bool _loaded = false;
  bool _saving = false;

  @override
  void initState() {
    super.initState();
    Discogs.currentToken().then((t) {
      if (!mounted) return;
      setState(() {
        _controller.text = t;
        _loaded = true;
      });
    });
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final has = _controller.text.trim().isNotEmpty;
    return Padding(
      padding: const EdgeInsets.only(top: 16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Padding(
            padding: const EdgeInsets.only(left: 4, bottom: 8),
            child: Text(
              'DISCOGS TOKEN',
              style: TextStyle(
                color: scheme.onSurfaceVariant,
                fontSize: 11,
                fontWeight: FontWeight.w700,
                letterSpacing: 0.8,
              ),
            ),
          ),
          Container(
            padding: const EdgeInsets.all(14),
            decoration: BoxDecoration(
              color: scheme.surfaceContainerHighest,
              borderRadius: BorderRadius.circular(16),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  has
                      ? 'On, bios and label art come from Discogs'
                      : 'Off, paste a personal token to turn it on',
                  style: TextStyle(
                    color: scheme.onSurfaceVariant,
                    fontSize: 13,
                  ),
                ),
                const SizedBox(height: 10),
                TextField(
                  controller: _controller,
                  obscureText: true,
                  readOnly: !_loaded,
                  style: const TextStyle(fontSize: 13),
                  decoration: const InputDecoration(
                    isDense: true,
                    hintText: 'Discogs personal access token',
                    border: OutlineInputBorder(),
                  ),
                  onChanged: (_) => setState(() {}),
                ),
                const SizedBox(height: 10),
                Row(
                  children: [
                    FilledButton(
                      onPressed: _saving
                          ? null
                          : () async {
                              final messenger =
                                  ScaffoldMessenger.of(context);
                              setState(() => _saving = true);
                              await Discogs.setToken(_controller.text);
                              if (!mounted) return;
                              setState(() => _saving = false);
                              messenger.showSnackBar(
                                SnackBar(
                                  content: Text(
                                    _controller.text.trim().isEmpty
                                        ? 'Discogs turned off'
                                        : 'Discogs token saved',
                                  ),
                                ),
                              );
                            },
                      child: Text(_saving ? 'Saving…' : 'Save'),
                    ),
                    const SizedBox(width: 8),
                    TextButton(
                      onPressed: () async {
                        try {
                          final uri = Uri.parse(
                              'https://www.discogs.com/settings/developers');
                          await launchUrl(uri,
                              mode: LaunchMode.externalApplication);
                        } catch (_) {}
                      },
                      child: const Text('Get a token'),
                    ),
                  ],
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}
