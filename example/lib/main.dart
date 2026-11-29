import 'package:aio_image_view/aio_image_view.dart';
import 'package:material_ui/material_ui.dart';

void main() {
  WidgetsFlutterBinding.ensureInitialized();
  imageCaches.initialize(metricsCallback: debugMetricsCallback);
  runApp(const MyApp());
}

class MyApp extends StatelessWidget {
  const MyApp({super.key});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'AIO Image View Example',
      theme: ThemeData(
        colorScheme: ColorScheme.fromSeed(seedColor: Colors.blue),
        useMaterial3: true,
      ),
      home: MyHomePage(
        title: 'AIO Image View Demo',
        clearUserCaches: imageCaches.clearUserCaches,
      ),
    );
  }
}

class MyHomePage extends StatefulWidget {
  const MyHomePage({
    super.key,
    required this.title,
    required this.clearUserCaches,
  });

  final String title;
  final Future<void> Function() clearUserCaches;

  @override
  State<MyHomePage> createState() => _MyHomePageState();
}

class _MyHomePageState extends State<MyHomePage> {
  // Simulate a user ID for auth-scoped caching
  static const _userId = 'user_123';
  bool _isLoggedIn = true;
  bool _isClearingCaches = false;

  @override
  void initState() {
    super.initState();
    imageCaches.setUserId(_userId);
  }

  Future<void> _toggleLogin() async {
    if (_isClearingCaches) return;

    if (!_isLoggedIn) {
      imageCaches.setUserId(_userId);
      setState(() => _isLoggedIn = true);
      _showMessage('Logged in. Private images are scoped to $_userId.');
      return;
    }

    setState(() => _isClearingCaches = true);
    try {
      await widget.clearUserCaches();
    } catch (_) {
      if (!mounted) return;
      setState(() => _isClearingCaches = false);
      _showMessage('Could not clear cached image files. Tap Logout to retry.');
      return;
    }
    if (!mounted) return;
    imageCaches.setUserId(null);
    setState(() {
      _isLoggedIn = false;
      _isClearingCaches = false;
    });
    _showMessage('Logged out. Avatar and content cache files cleared.');
  }

  void _showMessage(String message) {
    ScaffoldMessenger.of(context)
      ..clearSnackBars()
      ..showSnackBar(SnackBar(content: Text(message)));
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        backgroundColor: Theme.of(context).colorScheme.inversePrimary,
        title: Text(widget.title),
        actions: [
          IconButton(
            icon: Icon(_isLoggedIn ? Icons.logout : Icons.login),
            onPressed: _isClearingCaches ? null : _toggleLogin,
            tooltip: _isLoggedIn ? 'Logout' : 'Login',
          ),
        ],
      ),
      body: SingleChildScrollView(
        padding: const EdgeInsets.all(16.0),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const _SectionHeader('Standard Network Image'),
            const SizedBox(height: 10),
            const Center(
              child: ImageView(
                url:
                    'https://images.unsplash.com/photo-1682687220742-aba13b6e50ba?w=500&auto=format&fit=crop&q=60',
                height: 200,
                width: double.infinity,
                radius: 12,
                cacheBucket: ImageCacheBucket.content,
                placeholderWidget: Center(child: CircularProgressIndicator()),
                fit: BoxFit.cover,
              ),
            ),

            const SizedBox(height: 24),
            const _SectionHeader('Circular Avatar (User Scoped)'),
            Text(
              _isClearingCaches
                  ? 'Clearing cached image files…'
                  : _isLoggedIn
                  ? 'Logging out clears files from the avatar and content caches.'
                  : 'Log in to load the avatar.',
              style: const TextStyle(fontSize: 12, color: Colors.grey),
            ),
            const SizedBox(height: 10),
            if (_isLoggedIn && !_isClearingCaches)
              const Center(
                child: ImageView(
                  url:
                      'https://images.unsplash.com/photo-1535713875002-d1d0cf377fde?w=200&auto=format&fit=crop&q=60',
                  height: 100,
                  width: 100,
                  circular: true,
                  cacheBucket: ImageCacheBucket.avatar,
                  fit: BoxFit.cover,
                  errorWidget: Icon(Icons.person, size: 50),
                ),
              ),

            const SizedBox(height: 24),
            const _SectionHeader('Network Error Fallback'),
            const SizedBox(height: 10),
            const Center(
              child: ImageView(
                url: 'https://images.example.invalid/missing.jpg',
                height: 150,
                width: 150,
                radius: 8,
                backgroundColor: Colors.grey,
                errorText: 'Failed to load',
                cacheBucket: ImageCacheBucket.thumbnail,
              ),
            ),

            const SizedBox(height: 24),
            const _SectionHeader('Shimmer Effect Placeholder'),
            const SizedBox(height: 10),
            const Center(
              child: ImageView(
                // A large image to ensure loading takes a moment
                url:
                    'https://images.unsplash.com/photo-1472214103451-9374bd1c798e?w=1000&auto=format&fit=crop&q=60',
                height: 200,
                width: double.infinity,
                radius: 12,
                useShimmerEffect: true,
                fit: BoxFit.cover,
              ),
            ),
            const SizedBox(height: 24),
            const _SectionHeader('SVG Image'),
            const SizedBox(height: 10),
            const Center(
              child: ImageView(
                url:
                    'https://raw.githubusercontent.com/flutter/packages/flutter_svg-v2.3.0/'
                    'third_party/packages/flutter_svg/example/assets/flutter_logo.svg',
                height: 100,
                width: 100,
                isSVG: true,
                semanticLabel: 'Flutter logo',
                errorText: 'SVG unavailable',
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _SectionHeader extends StatelessWidget {
  final String title;

  const _SectionHeader(this.title);

  @override
  Widget build(BuildContext context) {
    return Text(
      title,
      style: const TextStyle(fontSize: 18, fontWeight: FontWeight.bold),
    );
  }
}
