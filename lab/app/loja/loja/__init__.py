"""Fábrica da aplicação.

Padrão de fábrica em vez de um objeto global: deixa a aplicação testável e é a
forma recomendada pelo Flask. Quem chama é o wsgi.py, que o gunicorn carrega.
"""

from flask import Flask


def criar_app():
    app = Flask(__name__)

    from .rotas import bp
    app.register_blueprint(bp)

    return app
