import 'dart:async';
import 'dart:convert';
import 'package:cloud_functions/cloud_functions.dart';
import 'package:in_app_purchase/in_app_purchase.dart';
import 'package:logger/logger.dart';
import '../../core/constants/dating_constants.dart';
import 'meta_events_service.dart';

/// Dating paketleri (tek seferlik, tüketilebilir) için Google Play / App
/// Store satın alma servisi.
///
/// Akış: buy() → mağaza → purchaseStream → sunucu doğrulama
/// (`verifyPurchase`) → yalnızca doğrulama OK ise completePurchase().
class DatingPurchaseService {
  final InAppPurchase _iap = InAppPurchase.instance;
  final Logger _logger = Logger();

  StreamSubscription<List<PurchaseDetails>>? _sub;

  /// Aynı satın alma (purchaseID) için sunucu doğrulamasının birden çok kez
  /// EŞ ZAMANLI başlatılmasını engeller (mağaza aynı satın almayı birden
  /// fazla event olarak yeniden gönderebilir — bkz. _onPurchaseUpdate).
  final Set<String> _verifying = {};

  /// Daha önce doğrulanmış işlemlerin SONUCU (key -> doğrulandı mı).
  ///
  /// Önceden burada sonuç tutmayan bir `_handled` kümesi vardı ve tekrar gelen
  /// event'ler `continue` ile sessizce atlanıyordu. Bu, bekleyen
  /// purchaseAndWait'in completer'ının hiç tamamlanmamasına → 3 dk timeout →
  /// "Satın alma tamamlanamadı" hatasına yol açıyordu (sunucu satın almayı
  /// başarıyla doğrulamış olsa bile). Artık sonuç saklanıyor ve tekrar gelen
  /// event'te bekleyen taraf ANINDA bilgilendiriliyor.
  final Map<String, bool> _results = {};

  /// Sunucunun KALICI olarak reddettiği satın almalar (2026-11-23; functions/purchaseCheck.js
  /// PERMANENT_REJECTS: başka hesaba tanımlı, ürün uyuşmazlığı, iade/iptal, test sınırı). Tekrar denemek
  /// sonucu değiştirmez; kapatılmazsa mağaza her açılışta yeniden teslim eder. Geçici hatalar ve bekleyen
  /// ödeme ("pending") burada YOK — onlar yeniden denenmek üzere açık kalır.
  final Set<String> _finalRejects = {};
  static const _permanentRejectReasons = {
    'owned-by-other', 'product-mismatch', 'bundle-mismatch', 'revoked', 'cancelled', 'sandbox-off', 'sandbox-limit',
  };

  static const Set<String> productIds = {
    // Yeni yapı (2026-09-21): AI foto paketleri + opsiyonel analiz eklentisi.
    DatingConfig.photoStarterSoloProductId,
    DatingConfig.photoStarterAnalysisAddOnProductId,
    DatingConfig.photoStandardSoloProductId,
    DatingConfig.photoStandardAnalysisAddOnProductId,
    DatingConfig.photoPremiumSoloProductId,
    DatingConfig.photoPremiumAnalysisAddOnProductId,
    // Eski ürünler — henüz mağazadan kaldırılmadı (Remove From Sale
    // yapılmadı), eski build'lerdeki kullanıcılar hâlâ bunları satın
    // alabiliyor/geri yükleyebiliyor. Bkz. dating_constants.dart GEÇİŞ NOTU.
    DatingConfig.analysisSingleProductId,
    DatingConfig.analysisStandardProductId,
    DatingConfig.photoStarterProductId,
    DatingConfig.photoStandardProductId,
    DatingConfig.photoPremiumProductId,
  };

  bool _available = false;
  List<ProductDetails> products = [];

  void Function(PurchaseDetails)? onPurchaseVerified;
  void Function(PurchaseDetails)? onPurchaseError;

  Future<void> init() async {
    _available = await _iap.isAvailable();
    if (!_available) {
      _logger.w('IAP mağazası kullanılamıyor (emülatör/yapılandırma).');
      return;
    }

    _sub ??= _iap.purchaseStream.listen(
      _onPurchaseUpdate,
      onError: (e) => _logger.e('Satın alma akışı hatası: $e'),
    );

    final resp = await _iap.queryProductDetails(productIds);
    if (resp.error != null) {
      _logger.e('Ürün sorgu hatası: ${resp.error}');
    }
    products = resp.productDetails;
    _logger.i('${products.length} dating paketi ürünü yüklendi.');
  }

  bool get isAvailable => _available;

  ProductDetails? productFor(String id) =>
      products.where((p) => p.id == id).firstOrNull;

  /// Kullanıcının bu oturumda başlattığı satın alma (Meta'ya yalnız bu gider).
  String? _pendingId;

  Future<void> buy(ProductDetails product) async {
    _pendingId = product.id;
    final param = PurchaseParam(productDetails: product);
    await _iap.buyConsumable(purchaseParam: param);
  }

  Future<void> restore() async {
    await _iap.restorePurchases();
  }

  /// Ürünü satın alır ve sunucu doğrulamasını bekler.
  /// Bir kez başarı olduktan sonra gelen hata event'leri yok sayılır
  /// (iOS aynı satın alma için birden fazla event gönderebilir).
  Future<bool> purchaseAndWait(String productId) async {
    if (!_available) await init();
    final product = productFor(productId);
    if (product == null) {
      _logger.e('Ürün bulunamadı: $productId');
      return false;
    }

    final completer = Completer<bool>();
    var succeeded = false;

    void onVerified(PurchaseDetails p) {
      if (p.productID != productId) return;
      succeeded = true;
      if (!completer.isCompleted) completer.complete(true);
    }

    void onError(PurchaseDetails p) {
      if (p.productID != productId) return;
      if (succeeded) {
        _logger.w('Başarı sonrası hata event yok sayıldı: ${p.productID}');
        return;
      }
      if (!completer.isCompleted) completer.complete(false);
    }

    final prevVerified = onPurchaseVerified;
    final prevError = onPurchaseError;
    onPurchaseVerified = onVerified;
    onPurchaseError = onError;
    try {
      await buy(product);
      return await completer.future.timeout(
        const Duration(minutes: 3),
        onTimeout: () => succeeded,
      );
    } catch (e) {
      _logger.e('purchaseAndWait hata: $e');
      return succeeded;
    } finally {
      onPurchaseVerified = prevVerified;
      onPurchaseError = prevError;
    }
  }

  /// Bir PurchaseDetails'i tekil olarak tanımlayan anahtar (dedup için).
  /// purchaseID bazı platformlarda/timing'lerde boş olabileceğinden
  /// serverVerificationData'ya düşer — aynı işlem için her zaman aynıdır.
  String _purchaseKey(PurchaseDetails p) =>
      p.purchaseID?.isNotEmpty == true
          ? p.purchaseID!
          : '${p.productID}:${p.verificationData.serverVerificationData}';

  Future<void> _onPurchaseUpdate(List<PurchaseDetails> purchases) async {
    for (final p in purchases) {
      if (p.status == PurchaseStatus.purchased ||
          p.status == PurchaseStatus.restored) {
        final key = _purchaseKey(p);

        // Aynı işlem ŞU AN doğrulanıyorsa atla — o çağrı bittiğinde bekleyen
        // taraf zaten bilgilendirilecek (çift doğrulama isteği önlenir).
        if (_verifying.contains(key)) continue;

        bool verified;
        var fresh = false;
        if (_results.containsKey(key)) {
          // Daha önce doğrulanmış. Sunucuya TEKRAR gitme (verifyPurchase
          // idempotent, ikinci kez kredi vermez) ama bekleyen tarafı MUTLAKA
          // bilgilendir — burada sessizce `continue` etmek, purchaseAndWait'i
          // timeout'a düşürüp başarılı satın almayı "tamamlanamadı" gösteren
          // hatanın ta kendisiydi.
          verified = _results[key]!;
          _logger.i('Tekrar gelen satın alma event\'i: ${p.productID} '
              '(önceki sonuç: $verified)');
        } else {
          _verifying.add(key);
          try {
            verified = await _verifyOnServer(p, key);
          } finally {
            _verifying.remove(key);
          }
          _results[key] = verified;
          fresh = true;
        }

        if (verified) {
          onPurchaseVerified?.call(p);
          _logger.i('Satın alma doğrulandı: ${p.productID}');
          // Meta'ya yalnız bu oturumda başlatılan, ilk kez doğrulanan satın alma gider.
          if (fresh && p.status == PurchaseStatus.purchased && p.productID == _pendingId) {
            _pendingId = null;
            final product = productFor(p.productID);
            if (product != null) {
              unawaited(MetaEventsService.instance.logPurchaseFromProduct(product));
            }
          }
        } else {
          onPurchaseError?.call(p);
          _logger.e('Satın alma doğrulanamadı: ${p.productID}');
        }

        // Doğrulanmış işlemi HER ZAMAN kapat — tekrar teslim edilen bir
        // işlemde de (yukarıdaki önbellek yolu) bu adım çalışmalı, aksi halde
        // işlem mağazada süresiz "tamamlanmamış" kalır ve her açılışta
        // yeniden teslim edilir. Doğrulanmayanlar bilinçli olarak KAPATILMAZ
        // ki geçici bir sunucu hatasından sonra yeniden denenebilsin.
        if (verified && p.pendingCompletePurchase) {
          await _iap.completePurchase(p).timeout(const Duration(seconds: 10), onTimeout: () {});
        } else if (!verified && _finalRejects.contains(key) && p.pendingCompletePurchase) {
          // Kalıcı ret: kapat ki her açılışta yeniden teslim edilip aynı hatayı vermesin.
          _logger.w('Kalıcı ret — işlem kapatılıyor: ${p.productID}');
          await _iap.completePurchase(p).timeout(const Duration(seconds: 10), onTimeout: () {});
        }
      } else if (p.status == PurchaseStatus.error) {
        onPurchaseError?.call(p);
        _logger.e('Satın alma hatası: ${p.error}');
        if (p.pendingCompletePurchase) {
          await _iap.completePurchase(p).timeout(const Duration(seconds: 10), onTimeout: () {});
        }
      } else if (p.status == PurchaseStatus.canceled) {
        onPurchaseError?.call(p);
        if (p.pendingCompletePurchase) {
          await _iap.completePurchase(p).timeout(const Duration(seconds: 10), onTimeout: () {});
        }
      }
    }
  }

  /// iOS StoreKit 2: serverVerificationData çoğu zaman JWS olur;
  /// App Store Server API transactionId ister.
  String _appleTransactionId(PurchaseDetails p) {
    final id = p.purchaseID;
    if (id != null && id.isNotEmpty && !id.contains('.')) return id;

    final raw = p.verificationData.serverVerificationData;
    final parts = raw.split('.');
    if (parts.length >= 2) {
      try {
        final payload = utf8.decode(base64Url.decode(_padBase64(parts[1])));
        final map = jsonDecode(payload) as Map<String, dynamic>;
        final tx = map['transactionId'] as String?;
        if (tx != null && tx.isNotEmpty) return tx;
        final orig = map['originalTransactionId'] as String?;
        if (orig != null && orig.isNotEmpty) return orig;
      } catch (e) {
        _logger.w('JWS decode başarısız: $e');
      }
    }
    return id ?? raw;
  }

  static String _padBase64(String input) {
    final rem = input.length % 4;
    if (rem == 0) return input;
    return input + ('=' * (4 - rem));
  }

  Future<bool> _verifyOnServer(PurchaseDetails p, String key) async {
    try {
      final source = p.verificationData.source;
      final isIos = source == 'app_store' || source.contains('app_store');
      final token = isIos
          ? _appleTransactionId(p)
          : p.verificationData.serverVerificationData;

      _logger.i(
          'verifyPurchase → ${p.productID} ${isIos ? 'ios' : 'android'} '
          'tokenLen=${token.length}');

      final result = await FirebaseFunctions.instanceFor(region: 'europe-west1')
          .httpsCallable('verifyPurchase')
          .call({
        'platform': isIos ? 'ios' : 'android',
        'productId': p.productID,
        'purchaseToken': token,
      });
      return result.data?['success'] == true;
    } on FirebaseFunctionsException catch (e) {
      _logger.e('verifyPurchase CF hata: ${e.code} ${e.message}');
      final d = e.details;
      final reason = d is Map ? d['reason'] : null;
      if (e.code == 'failed-precondition' && _permanentRejectReasons.contains(reason)) {
        _finalRejects.add(key);
      }
      return false;
    } catch (e) {
      _logger.e('verifyPurchase çağrısı başarısız: $e');
      return false;
    }
  }

  void dispose() {
    _sub?.cancel();
    _sub = null;
  }
}
